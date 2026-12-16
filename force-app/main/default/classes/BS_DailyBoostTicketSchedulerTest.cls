@isTest
private class BS_DailyBoostTicketSchedulerTest {

    private static Integer billCounter = 0;

    @TestSetup
    static void setup() {
        Account acc = new Account(Name = 'Test Acc');
        insert acc;
        insert new ARN_Account__c(Name = 'Test ARN Account');
        ARN_Payor_Master__c masterPayor = new ARN_Payor_Master__c(
            Name = 'Test Payor', Account__c = acc.Id, Bill_Status_Instructions__c = 'Test Instructions');
        insert masterPayor;
        insert new ARN_Payors__c(Name = 'Test Payor', ARN_Payor_Master__c = masterPayor.Id);
        insert new Boost_Patient_Claim__c(Name = 'Claim 1', ARN_Payor_Master__c = masterPayor.Id);
    }

    private static Id claimId() {
        return [SELECT Id FROM Boost_Patient_Claim__c LIMIT 1].Id;
    }

    private static Boost__c newBill(Id claimId, Integer followUpInDays) {
        billCounter++;
        return new Boost__c(
            Name = 'TESTBILL' + billCounter,
            Boost_Patient_Claim__c = claimId,
            Follow_up_Date__c = Date.today().addDays(followUpInDays),
            ARN_Account__c = [SELECT Id FROM ARN_Account__c LIMIT 1].Id,
            ARN_Payor__c = [SELECT Id FROM ARN_Payors__c LIMIT 1].Id
        );
    }

    private static void insertBills(List<Boost__c> bills) {
        List<Date> followUps = new List<Date>();
        for (Boost__c bill : bills) {
            followUps.add(bill.Follow_up_Date__c);
        }
        insert bills;
        List<Boost__c> fixes = new List<Boost__c>();
        for (Integer i = 0; i < bills.size(); i++) {
            fixes.add(new Boost__c(Id = bills[i].Id, Follow_up_Date__c = followUps[i]));
        }
        update fixes;
    }

    private static void insertBill(Boost__c bill) {
        insertBills(new List<Boost__c>{ bill });
    }

    private static Boost_Claim_Case__c newTicket(Id claimId, String name, String status, Id ownerId) {
        Boost_Claim_Case__c ticket = new Boost_Claim_Case__c(
            Name = name,
            Description__c = name,
            Status__c = status,
            Follow_up_date__c = Date.today().addDays(14),
            Boost_Patient_Claim__c = claimId,
            Next_steps__c = 'Status all bills related to this ticket'
        );
        if (ownerId != null) {
            ticket.OwnerId = ownerId;
        }
        return ticket;
    }

    private static Id queueId(String developerName) {
        return [SELECT Id FROM Group WHERE Type = 'Queue' AND DeveloperName = :developerName LIMIT 1].Id;
    }

    private static List<Boost_Claim_Case__c> statusInquiryTickets(Id claimId) {
        return [SELECT Id, OwnerId, Status__c FROM Boost_Claim_Case__c
                WHERE Boost_Patient_Claim__c = :claimId AND Name = 'Status Inquiry'
                ORDER BY CreatedDate ASC];
    }

    private static Id linkedTicket(Id billId) {
        return [SELECT Boost_Claim_Case__c FROM Boost__c WHERE Id = :billId].Boost_Claim_Case__c;
    }

    private static Integer summaryPostCount(Id ticketId) {
        Integer count = 0;
        for (FeedItem post : [SELECT Body FROM FeedItem WHERE ParentId = :ticketId AND Type = 'TextPost']) {
            if (post.Body != null && post.Body.contains('Additional bills were associated')) {
                count++;
            }
        }
        return count;
    }

    private static void runJob() {
        Test.startTest();
        BS_DailyBoostTicketScheduler.run();
        Test.stopTest();
    }

    @isTest
    static void createsTicketAndGroupsBillsDueWithinSevenDays() {
        Id claim = claimId();
        Boost__c overdue  = newBill(claim, -1);
        Boost__c dueSoon  = newBill(claim, 3);
        Boost__c dueLater = newBill(claim, 10);
        insertBills(new List<Boost__c>{ overdue, dueSoon, dueLater });

        runJob();

        List<Boost_Claim_Case__c> tickets = statusInquiryTickets(claim);
        System.assertEquals(1, tickets.size(), 'One Status Inquiry ticket should be created');
        System.assertEquals(queueId(System.Label.DailyBoostTicketSchedulerQueueName), tickets[0].OwnerId);
        System.assertEquals('Open', tickets[0].Status__c);
        System.assertEquals(tickets[0].Id, linkedTicket(overdue.Id), 'Overdue bill should be linked');
        System.assertEquals(tickets[0].Id, linkedTicket(dueSoon.Id), 'Bill due within 7 days should be grouped');
        System.assertEquals(null, linkedTicket(dueLater.Id), 'Bill due after 7 days should not be linked');
        System.assertEquals(0, summaryPostCount(tickets[0].Id), 'New tickets do not get a summary post');
    }

    @isTest
    static void noTicketWhenNoBillIsDue() {
        Id claim = claimId();
        insertBills(new List<Boost__c>{ newBill(claim, 3), newBill(claim, 5) });

        runJob();

        System.assertEquals(0, statusInquiryTickets(claim).size());
        System.assertEquals(0, [SELECT COUNT() FROM Boost__c WHERE Boost_Claim_Case__c != null]);
    }

    @isTest
    static void reusesTicketOwnedByContinuedQueueAndPostsSummary() {
        Id claim = claimId();
        Boost_Claim_Case__c existing = newTicket(claim, 'Status Inquiry', 'Open', queueId('AR'));
        insert existing;
        Boost__c overdue = newBill(claim, -2);
        insertBill(overdue);

        runJob();

        System.assertEquals(1, statusInquiryTickets(claim).size(), 'No duplicate ticket should be created');
        System.assertEquals(existing.Id, linkedTicket(overdue.Id));
        System.assertEquals(1, summaryPostCount(existing.Id), 'One consolidated Chatter post expected');
    }

    @isTest
    static void reusesTicketOwnedByUser() {
        Id claim = claimId();
        Boost_Claim_Case__c existing = newTicket(claim, 'Status Inquiry', 'Open', UserInfo.getUserId());
        insert existing;
        Boost__c overdue = newBill(claim, -1);
        insertBill(overdue);

        runJob();

        System.assertEquals(1, statusInquiryTickets(claim).size(), 'No duplicate ticket should be created');
        System.assertEquals(existing.Id, linkedTicket(overdue.Id));
    }

    @isTest
    static void linksToOldestTicketWhenDuplicatesExist() {
        Id claim = claimId();
        Boost_Claim_Case__c older = newTicket(claim, 'Status Inquiry', 'Open', null);
        Boost_Claim_Case__c newer = newTicket(claim, 'Status Inquiry', 'Open', null);
        insert new List<Boost_Claim_Case__c>{ older, newer };
        Test.setCreatedDate(older.Id, Datetime.now().addDays(-10));
        Boost__c overdue = newBill(claim, -1);
        insertBill(overdue);

        runJob();

        System.assertEquals(2, statusInquiryTickets(claim).size(), 'No new ticket should be created');
        System.assertEquals(older.Id, linkedTicket(overdue.Id), 'Bill should go to the oldest active ticket');
    }

    @isTest
    static void processingBillsDoNotCreateTickets() {
        Id claim = claimId();
        Boost__c processing = newBill(claim, -1);
        processing.ARN_Status__c = 'Processing';
        insertBill(processing);

        runJob();

        System.assertEquals(0, statusInquiryTickets(claim).size());
        System.assertEquals(null, linkedTicket(processing.Id));
    }

    @isTest
    static void reopenedBillOnClosedTicketIsRelinked() {
        Id claim = claimId();
        Boost_Claim_Case__c closedTicket = newTicket(claim, 'Status Inquiry', 'Closed', null);
        insert closedTicket;
        Boost__c reopened = newBill(claim, -1);
        reopened.Boost_Claim_Case__c = closedTicket.Id;
        insertBill(reopened);

        runJob();

        Id newTicketId = linkedTicket(reopened.Id);
        System.assertNotEquals(closedTicket.Id, newTicketId, 'Reopened bill should move off the closed ticket');
        System.assertEquals('Open', [SELECT Status__c FROM Boost_Claim_Case__c WHERE Id = :newTicketId].Status__c);
    }

    @isTest
    static void closesOnlyEmptyStatusInquiryTicketsWithoutOpenTasks() {
        Id claim = claimId();
        Boost_Claim_Case__c empty     = newTicket(claim, 'Status Inquiry', 'Open', null);
        Boost_Claim_Case__c withTask  = newTicket(claim, 'Status Inquiry', 'Open', null);
        Boost_Claim_Case__c otherType = newTicket(claim, 'Other Ticket', 'Open', null);
        List<Boost_Claim_Case__c> tickets = new List<Boost_Claim_Case__c>{ empty, withTask, otherType };
        for (Boost_Claim_Case__c ticket : tickets) {
            ticket.Open_Bills_Related_to_Ticket__c = 0;
        }
        insert tickets;
        insert new Task(WhatId = withTask.Id, Subject = 'Call payor', Status = 'Not Started');

        runJob();

        Map<Id, Boost_Claim_Case__c> result = new Map<Id, Boost_Claim_Case__c>(
            [SELECT Id, Status__c FROM Boost_Claim_Case__c WHERE Id IN :tickets]);
        System.assertEquals('Closed', result.get(empty.Id).Status__c);
        System.assertEquals('Open', result.get(withTask.Id).Status__c, 'Open non-SLA Task = outstanding manual work');
        System.assertEquals('Open', result.get(otherType.Id).Status__c, 'Only Status Inquiry tickets are auto-closed');
    }

    @isTest
    static void ticketReceivingBillsIsNotClosedInSameRun() {
        Id claim = claimId();
        Boost_Claim_Case__c existing = newTicket(claim, 'Status Inquiry', 'Open', null);
        existing.Open_Bills_Related_to_Ticket__c = 0;
        insert existing;
        insertBill(newBill(claim, -1));

        runJob();

        System.assertEquals('Open', [SELECT Status__c FROM Boost_Claim_Case__c WHERE Id = :existing.Id].Status__c);
    }

    @isTest
    static void chatterBodyIsCapped() {
        List<Boost__c> bills = new List<Boost__c>();
        for (Integer i = 0; i < BS_DailyBoostTicketScheduler.MAX_BILLS_PER_POST + 5; i++) {
            bills.add(new Boost__c(Follow_up_Date__c = Date.today()));
        }
        String body = BS_DailyBoostTicketScheduler.buildChatterBody(bills);
        System.assert(body.contains('...and 5 more bill(s).'), body);
    }

    @isTest
    static void chatterBodyShowsDosRange() {
        Date dosStart = Date.today().addDays(-10);
        Date dosEnd   = Date.today().addDays(-5);
        Boost__c bill = new Boost__c(DOS_Start__c = dosStart, DOS_End__c = dosEnd, Follow_up_Date__c = Date.today());

        String body = BS_DailyBoostTicketScheduler.buildChatterBody(new List<Boost__c>{ bill });

        System.assert(body.contains(dosStart.format() + ' - ' + dosEnd.format()), body);
    }

    @isTest
    static void openSlaTaskDoesNotBlockClosure() {
        Id claim = claimId();
        Boost_Claim_Case__c ticket = newTicket(claim, 'Status Inquiry', 'Open', null);
        ticket.Open_Bills_Related_to_Ticket__c = 0;
        insert ticket;
        insert new Task(WhatId = ticket.Id,
                        Subject = BS_DailyBoostTicketScheduler.SLA_TASK_SUBJECT,
                        Status = 'Not Started');

        runJob();

        System.assertEquals('Closed', [SELECT Status__c FROM Boost_Claim_Case__c WHERE Id = :ticket.Id].Status__c,
            'Open Boost Ticket SLA task should not prevent closure');
    }

    @isTest
    static void otherOpenTaskBlocksClosureEvenWithSlaTask() {
        Id claim = claimId();
        Boost_Claim_Case__c ticket = newTicket(claim, 'Status Inquiry', 'Open', null);
        ticket.Open_Bills_Related_to_Ticket__c = 0;
        insert ticket;
        insert new List<Task>{
            new Task(WhatId = ticket.Id, Subject = BS_DailyBoostTicketScheduler.SLA_TASK_SUBJECT, Status = 'Not Started'),
            new Task(WhatId = ticket.Id, Subject = 'Call payor', Status = 'Not Started')
        };

        runJob();

        System.assertEquals('Open', [SELECT Status__c FROM Boost_Claim_Case__c WHERE Id = :ticket.Id].Status__c,
            'Any non-SLA open task should still block closure');
    }

    @isTest
    static void doesNotCloseWhenEveryCandidateHasOpenTask() {
        Id claim = claimId();
        Boost_Claim_Case__c withTask = newTicket(claim, 'Status Inquiry', 'Open', null);
        withTask.Open_Bills_Related_to_Ticket__c = 0;
        insert withTask;
        insert new Task(WhatId = withTask.Id, Subject = 'Call payor', Status = 'Not Started');

        runJob();

        System.assertEquals('Open', [SELECT Status__c FROM Boost_Claim_Case__c WHERE Id = :withTask.Id].Status__c);
    }
    
    @isTest
    static void closureLimitAppliesOnlyToTicketsThatQualify() {
        Id claim = claimId();
        Boost_Claim_Case__c blocked1 = newTicket(claim, 'Status Inquiry', 'Open', null);
        Boost_Claim_Case__c blocked2 = newTicket(claim, 'Status Inquiry', 'Open', null);
        Boost_Claim_Case__c eligible = newTicket(claim, 'Status Inquiry', 'Open', null);
        List<Boost_Claim_Case__c> tickets = new List<Boost_Claim_Case__c>{ blocked1, blocked2, eligible };
            for (Boost_Claim_Case__c t : tickets) {
                t.Open_Bills_Related_to_Ticket__c = 0;
            }
        insert tickets;
        Test.setCreatedDate(blocked1.Id, Datetime.now().addDays(-20));
        Test.setCreatedDate(blocked2.Id, Datetime.now().addDays(-19));
        insert new List<Task>{
            new Task(WhatId = blocked1.Id, Subject = 'Call payor', Status = 'Not Started'),
                new Task(WhatId = blocked2.Id, Subject = 'Call payor', Status = 'Not Started')
                };
                    BS_DailyBoostTicketScheduler.maxTicketsToClose = 1;
     runJob();
        Map<Id, Boost_Claim_Case__c> result = new Map<Id, Boost_Claim_Case__c>(
            [SELECT Id, Status__c FROM Boost_Claim_Case__c WHERE Id IN :tickets]);
        System.assertEquals('Closed', result.get(eligible.Id).Status__c,
                            'Eligible ticket must not be starved by blocked tickets');
        System.assertEquals('Open', result.get(blocked1.Id).Status__c);
        System.assertEquals('Open', result.get(blocked2.Id).Status__c);
    }
    
    @isTest
    static void closureLimitCapsNumberOfTicketsClosed() {
        Id claim = claimId();
        List<Boost_Claim_Case__c> tickets = new List<Boost_Claim_Case__c>();
        for (Integer i = 0; i < 3; i++) {
            Boost_Claim_Case__c t = newTicket(claim, 'Status Inquiry', 'Open', null);
            t.Open_Bills_Related_to_Ticket__c = 0;
            tickets.add(t);
        }
    insert tickets;
    BS_DailyBoostTicketScheduler.maxTicketsToClose = 2;

    runJob();

    System.assertEquals(2, [SELECT COUNT() FROM Boost_Claim_Case__c WHERE Id IN :tickets AND Status__c = 'Closed'],
        'Only the limit number of eligible tickets should be closed in one run');
    System.assertEquals(1, [SELECT COUNT() FROM Boost_Claim_Case__c WHERE Id IN :tickets AND Status__c = 'Open'],
        'Remaining eligible ticket waits for the next run');
    }

    @isTest
    static void existingTicketReceivesBillsDueWithin7DaysWithoutDueBill() {
        Id claim = claimId();
        Boost_Claim_Case__c existing = newTicket(claim, 'Status Inquiry', 'Open', null);
        insert existing;
        Date originalFollowUp = existing.Follow_up_date__c;
        Boost__c dueSoon  = newBill(claim, 3);
        Boost__c dueLater = newBill(claim, 10);
        insertBills(new List<Boost__c>{ dueSoon, dueLater });

        runJob();

        System.assertEquals(existing.Id, linkedTicket(dueSoon.Id), 'Bill due within 7 days joins the active ticket');
        System.assertEquals(null, linkedTicket(dueLater.Id), 'Bill due after 7 days is not linked');
        System.assertEquals(1, summaryPostCount(existing.Id), 'One consolidated Chatter post expected');
        System.assertEquals(originalFollowUp,
            [SELECT Follow_up_date__c FROM Boost_Claim_Case__c WHERE Id = :existing.Id].Follow_up_date__c,
            'Existing ticket follow-up date must not change');
        System.assertEquals(1, statusInquiryTickets(claim).size(), 'No new ticket should be created');
    }

    @isTest
    static void repeatedRunsDoNotCreateDuplicateTickets() {
        Id claim = claimId();
        insertBills(new List<Boost__c>{ newBill(claim, -1), newBill(claim, 4) });

        Test.startTest();
        BS_DailyBoostTicketScheduler.run();
        BS_DailyBoostTicketScheduler.run();
        BS_DailyBoostTicketScheduler.run();
        Test.stopTest();

        List<Boost_Claim_Case__c> tickets = statusInquiryTickets(claim);
        System.assertEquals(1, tickets.size(), 'Repeated runs must not create duplicate tickets');
        System.assertEquals(0, summaryPostCount(tickets[0].Id), 'No summary post on a ticket created by the job');
    }

    @isTest
    static void repeatedRunsDoNotDuplicateChatterPosts() {
        Id claim = claimId();
        Boost_Claim_Case__c existing = newTicket(claim, 'Status Inquiry', 'Open', null);
        insert existing;
        insertBill(newBill(claim, 2));

        Test.startTest();
        BS_DailyBoostTicketScheduler.run();
        BS_DailyBoostTicketScheduler.run();
        Test.stopTest();

        System.assertEquals(1, summaryPostCount(existing.Id), 'Second run finds no new bills, so no second post');
        System.assertEquals(1, statusInquiryTickets(claim).size());
    }

    @isTest
    static void logsErrorWhenQueueIsMissing() {
        Id claim = claimId();
        Boost__c overdue = newBill(claim, -1);
        insertBill(overdue);
        BS_DailyBoostTicketScheduler.queueNameOverride = 'BS_Queue_That_Does_Not_Exist';

        runJob();

        System.assertEquals(0, statusInquiryTickets(claim).size(), 'No ticket without a queue');
        System.assertEquals(null, linkedTicket(overdue.Id));
        System.assertEquals(1, [SELECT COUNT() FROM Error_Log__c WHERE Source_Element__c = 'Unhandled exception'],
            'Missing queue should be logged');
    }

    @isTest
    static void logsErrorWhenTicketCannotBeCreated() {
        // A queue that does not support Boost_Claim_Case__c, so the ticket insert fails
        Group badQueue = new Group(Name = 'BS Test No Ticket Queue', DeveloperName = 'BS_Test_No_Ticket_Queue', Type = 'Queue');
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert badQueue;
        }
        Id claim = claimId();
        Boost__c overdue = newBill(claim, -1);
        insertBill(overdue);
        BS_DailyBoostTicketScheduler.queueNameOverride = badQueue.DeveloperName;

        runJob();

        System.assertEquals(0, statusInquiryTickets(claim).size(), 'Ticket insert should fail');
        System.assertEquals(null, linkedTicket(overdue.Id), 'Bill stays unlinked and is retried next run');
        System.assertEquals(1, [SELECT COUNT() FROM Error_Log__c WHERE Source_Element__c LIKE 'Create ticket for claim%'],
            'Failed ticket creation should be logged');
    }

    @isTest
    static void scheduledExecutionRunsJob() {
        Id claim = claimId();
        insertBill(newBill(claim, -1));

        Test.startTest();
        System.schedule('BS_DailyBoostTicketSchedulerTest', '0 0 0 15 3 ? 2042', new BS_DailyBoostTicketScheduler());
        Test.stopTest();

        System.assertEquals(1, statusInquiryTickets(claim).size());
    }
}