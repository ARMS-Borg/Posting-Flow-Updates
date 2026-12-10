/**
 * BS_DailyBoostTicketScheduler
 *
 * Runs daily.
 *   1. Re-uses the claim's active "Status Inquiry" ticket (any owner, oldest wins) or,
 *      when none exists, creates one-but only if the claim has at least one open bill
 *      that is due today or overdue.
 *   2. Links all of the claim's open, unassociated bills due within the next 7 days to
 *      that ticket (including bills that reopened while linked to a closed ticket).
 *      Claims that already have an active Status Inquiry receive these bills even when
 *      none of them is due yet. Existing ticket follow-up dates are never changed.
 *   3. Posts one consolidated Chatter summary on each EXISTING ticket that received bills.
 * Finally, closes Status Inquiry tickets that have no open bills and no open Tasks
 * (open 'Boost Ticket SLA' Tasks are ignored).
 */
global class BS_DailyBoostTicketScheduler implements Schedulable {

    @TestVisible private static final String  TICKET_NAME = 'Status Inquiry';
    @TestVisible private static final String  STATUS_OPEN = 'Open';
    @TestVisible private static final String  STATUS_CLOSED = 'Closed';
    @TestVisible private static final String  SLA_TASK_SUBJECT = 'Boost Ticket SLA';
    @TestVisible private static final Integer GROUPING_WINDOW_DAYS = 7;
    @TestVisible private static final Integer MAX_BILLS_PER_POST = 50;
    @TestVisible private static Integer maxTicketsToClose = 2000;
    @TestVisible private static String queueNameOverride;
    private static final Integer MAX_CLOSE_CANDIDATES = 20000;
    private static final String LOG_NAME = 'BS_DailyBoostTicketScheduler';

    public class SchedulerException extends Exception {}

    global void execute(SchedulableContext ctx) {
        run();
    }

    public static void run() {
        List<Error_Log__c> logs = new List<Error_Log__c>();
        try {
            Set<Id> touchedTicketIds = assignBillsToTickets(logs);
            closeCompletedTickets(touchedTicketIds, logs);
        } catch (Exception e) {
            logs.add(buildLog('Unhandled exception', e.getMessage() + '\n' + e.getStackTraceString()));
        }
        saveLogs(logs);
    }

    private static Set<Id> assignBillsToTickets(List<Error_Log__c> logs) {

        // eligible bills (due within the grouping window), grouped by claim
        Map<Id, List<Boost__c>> claimToBills = new Map<Id, List<Boost__c>>();
        Set<Id> dueClaimIds = new Set<Id>(); // claims with a bill due today or overdue
        for (Boost__c bill : [
                SELECT Id, Boost_Patient_Claim__c, Claim_Number__c, DOS_Start__c, DOS_End__c,
                       Follow_up_Date__c, Days_from_Follow_Up_Date__c
                FROM Boost__c
                WHERE One1_Incomplete_bills_without_Processing__c = 1
                  AND Boost_Patient_Claim__c != null
                  AND Days_from_Follow_Up_Date__c <= :GROUPING_WINDOW_DAYS
                  AND (Boost_Claim_Case__c = null OR Boost_Claim_Case__r.Status__c = :STATUS_CLOSED)]) {

            Id claimId = bill.Boost_Patient_Claim__c;
            if (!claimToBills.containsKey(claimId)) {
                claimToBills.put(claimId, new List<Boost__c>());
            }
            claimToBills.get(claimId).add(bill);

            // A new ticket is only created when at least one bill is due today or overdue
            if (bill.Days_from_Follow_Up_Date__c <= 0) {
                dueClaimIds.add(claimId);
            }
        }
        if (claimToBills.isEmpty()) {
            return new Set<Id>();
        }

        // active Status Inquiry ticket per claim - ANY owner; oldest wins if duplicates exist
        Map<Id, Id> claimToTicketId = new Map<Id, Id>();
        for (Boost_Claim_Case__c ticket : [
                SELECT Id, Boost_Patient_Claim__c
                FROM Boost_Claim_Case__c
                WHERE Name = :TICKET_NAME
                  AND Status__c != :STATUS_CLOSED
                  AND Boost_Patient_Claim__c IN :claimToBills.keySet()
                ORDER BY CreatedDate ASC]) {
            if (!claimToTicketId.containsKey(ticket.Boost_Patient_Claim__c)) {
                claimToTicketId.put(ticket.Boost_Patient_Claim__c, ticket.Id);
            }
        }
        Set<Id> existingTicketIds = new Set<Id>(claimToTicketId.values());

        // create tickets only for due/overdue claims that have none (adds them to claimToTicketId)
        createTickets(dueClaimIds, claimToTicketId, logs);

        // link ALL eligible bills (due within 7 days) of every claim that now has an active ticket
        List<Boost__c> billsToLink = new List<Boost__c>();
        List<Boost__c> sourceBills = new List<Boost__c>();
        for (Id claimId : claimToTicketId.keySet()) {
            Id ticketId = claimToTicketId.get(claimId);
            for (Boost__c bill : claimToBills.get(claimId)) {
                billsToLink.add(new Boost__c(Id = bill.Id, Boost_Claim_Case__c = ticketId));
                sourceBills.add(bill);
            }
        }

        Map<Id, List<Boost__c>> existingTicketToLinkedBills = new Map<Id, List<Boost__c>>();
        if (!billsToLink.isEmpty()) {
            List<Database.SaveResult> results = Database.update(billsToLink, false);
            for (Integer i = 0; i < results.size(); i++) {
                Id ticketId = billsToLink[i].Boost_Claim_Case__c;
                if (!results[i].isSuccess()) {
                    logs.add(buildLog('Link bill ' + billsToLink[i].Id + ' to ticket ' + ticketId, results[i].getErrors()));
                } else if (existingTicketIds.contains(ticketId)) {
                    if (!existingTicketToLinkedBills.containsKey(ticketId)) {
                        existingTicketToLinkedBills.put(ticketId, new List<Boost__c>());
                    }
                    existingTicketToLinkedBills.get(ticketId).add(sourceBills[i]);
                }
            }
        }

        // one consolidated Chatter post per existing ticket that received bills
        postChatterSummaries(existingTicketToLinkedBills, logs);

        return new Set<Id>(claimToTicketId.values());
    }

    private static void createTickets(Set<Id> claimIds, Map<Id, Id> claimToTicketId, List<Error_Log__c> logs) {
        List<Boost_Claim_Case__c> newTickets = new List<Boost_Claim_Case__c>();
        for (Id claimId : claimIds) {
            if (!claimToTicketId.containsKey(claimId)) {
                newTickets.add(new Boost_Claim_Case__c(
                    Name = TICKET_NAME,
                    Description__c = TICKET_NAME,
                    Status__c = STATUS_OPEN,
                    Follow_up_date__c = Date.today(),
                    Boost_Patient_Claim__c = claimId,
                    Next_steps__c = 'Status all bills related to this ticket'
                ));
            }
        }
        if (newTickets.isEmpty()) {
            return;
        }

        Id queueId = getInitialQueueId();
        for (Boost_Claim_Case__c ticket : newTickets) {
            ticket.OwnerId = queueId;
        }

        List<Database.SaveResult> results = Database.insert(newTickets, false);
        for (Integer i = 0; i < results.size(); i++) {
            if (results[i].isSuccess()) {
                claimToTicketId.put(newTickets[i].Boost_Patient_Claim__c, results[i].getId());
            } else {
                logs.add(buildLog('Create ticket for claim ' + newTickets[i].Boost_Patient_Claim__c, results[i].getErrors()));
            }
        }
    }

    private static Id getInitialQueueId() {
        String developerName = String.isNotBlank(queueNameOverride) ? queueNameOverride : System.Label.DailyBoostTicketSchedulerQueueName;
        List<Group> queues = [SELECT Id FROM Group WHERE Type = 'Queue' AND DeveloperName = :developerName LIMIT 1];
        if (queues.isEmpty()) {
            throw new SchedulerException('Queue not found for label DailyBoostTicketSchedulerQueueName: ' + developerName);
        }
        return queues[0].Id;
    }

    // ---------------------------------------------------------------------
    // Chatter
    // ---------------------------------------------------------------------
    private static void postChatterSummaries(Map<Id, List<Boost__c>> ticketToBills, List<Error_Log__c> logs) {
        if (ticketToBills.isEmpty()) {
            return;
        }
        List<FeedItem> posts = new List<FeedItem>();
        for (Id ticketId : ticketToBills.keySet()) {
            posts.add(new FeedItem(
                ParentId = ticketId,
                IsRichText = true,
                Body = buildChatterBody(ticketToBills.get(ticketId))
            ));
        }
        List<Database.SaveResult> results = Database.insert(posts, false);
        for (Integer i = 0; i < results.size(); i++) {
            if (!results[i].isSuccess()) {
                logs.add(buildLog('Chatter post on ticket ' + posts[i].ParentId, results[i].getErrors()));
            }
        }
    }

    @TestVisible
    private static String buildChatterBody(List<Boost__c> bills) {
        String body = '<p>Additional bills were associated with this Status Inquiry during overnight processing:</p><ul>';
        Integer shown = Math.min(bills.size(), MAX_BILLS_PER_POST);
        for (Integer i = 0; i < shown; i++) {
            Boost__c bill = bills[i];
            body += '<li>Claim #: ' + escape(bill.Claim_Number__c)
                  + ' | DOS: ' + formatDos(bill)
                  + ' | Follow-up Date: ' + formatDate(bill.Follow_up_Date__c)
                  + '</li>';
        }
        body += '</ul>';
        if (bills.size() > shown) {
            body += '<p>...and ' + (bills.size() - shown) + ' more bill(s).</p>';
        }
        return body;
    }

    private static String formatDos(Boost__c bill) {
        String dos = formatDate(bill.DOS_Start__c);
        if (bill.DOS_End__c != null && bill.DOS_End__c != bill.DOS_Start__c) {
            dos += ' - ' + formatDate(bill.DOS_End__c);
        }
        return dos;
    }

    private static String formatDate(Date value) {
        return value == null ? '-' : value.format();
    }

    private static String escape(Object value) {
        return value == null ? '-' : String.valueOf(value).escapeHtml4();
    }

    // ---------------------------------------------------------------------
    // close Status Inquiry tickets with no open bills and no open Tasks
    // (open 'Boost Ticket SLA' Tasks are ignored)
    // ---------------------------------------------------------------------
    private static void closeCompletedTickets(Set<Id> touchedTicketIds, List<Error_Log__c> logs) {
    List<Boost_Claim_Case__c> candidateTickets = [
        SELECT Id, Status__c
        FROM Boost_Claim_Case__c
        WHERE Name = :TICKET_NAME
          AND Status__c != :STATUS_CLOSED
          AND Open_Bills_Related_to_Ticket__c = 0
          AND Id NOT IN :touchedTicketIds
        ORDER BY CreatedDate ASC
        LIMIT :MAX_CLOSE_CANDIDATES
    ];
    if (candidateTickets.isEmpty()) {
        return;
    }

    // tickets with outstanding manual work (open Tasks except 'Boost Ticket SLA')
    Set<Id> ticketsWithOpenTasks = new Set<Id>();
    for (Task openTask : [
            SELECT WhatId
            FROM Task
            WHERE WhatId IN :new Map<Id, Boost_Claim_Case__c>(candidateTickets).keySet()
              AND IsClosed = false
              AND Subject != :SLA_TASK_SUBJECT]) {
        ticketsWithOpenTasks.add(openTask.WhatId);
    }

    List<Boost_Claim_Case__c> ticketsToClose = new List<Boost_Claim_Case__c>();
    for (Boost_Claim_Case__c ticket : candidateTickets) {
        if (ticketsToClose.size() >= maxTicketsToClose) {
            break;
        }
        if (!ticketsWithOpenTasks.contains(ticket.Id)) {
            ticket.Status__c = STATUS_CLOSED;
            ticketsToClose.add(ticket);
        }
    }
    if (ticketsToClose.isEmpty()) {
        return;
    }

    List<Database.SaveResult> results = Database.update(ticketsToClose, false);
    for (Integer i = 0; i < results.size(); i++) {
        if (!results[i].isSuccess()) {
            logs.add(buildLog('Close ticket ' + ticketsToClose[i].Id, results[i].getErrors()));
        }
    }
}

    // ---------------------------------------------------------------------
    // Error logging (Error_Log__c)
    // ---------------------------------------------------------------------
    private static Error_Log__c buildLog(String context, List<Database.Error> errors) {
        List<String> messages = new List<String>();
        for (Database.Error err : errors) {
            messages.add(err.getStatusCode() + ': ' + err.getMessage());
        }
        return buildLog(context, String.join(messages, '; '));
    }

    private static Error_Log__c buildLog(String context, String message) {
        return new Error_Log__c(
            Name = LOG_NAME,
            Source__c = 'Apex',
            Severity__c = 'ERROR',
            Source_Element__c = truncate(context, Error_Log__c.Source_Element__c),
            Error_Message__c = truncate(message, Error_Log__c.Error_Message__c)
        );
    }

    private static String truncate(String value, Schema.SObjectField field) {
        Integer maxLength = field.getDescribe().getLength();
        return (value != null && maxLength > 0 && value.length() > maxLength) ? value.left(maxLength) : value;
    }

    private static void saveLogs(List<Error_Log__c> logs) {
        if (logs.isEmpty()) {
            return;
        }
        for (Error_Log__c log : logs) {
            System.debug(LoggingLevel.ERROR, log.Source_Element__c + ' -> ' + log.Error_Message__c);
        }
        Database.insert(logs, false);
    }
}