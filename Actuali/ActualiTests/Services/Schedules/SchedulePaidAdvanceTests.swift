import Foundation
import GRDB
import Testing
@testable import Actuali

/// GH #1007: a paid schedule moves on to its next date without the web app,
/// right after posting by hand and in the poster's daily pass. Dates are
/// worked out by hand from loot-core's schedules/app.ts.
@MainActor
struct SchedulePaidAdvanceTests {
    /// Friday. The reported schedule repeats on Wednesdays every two weeks:
    /// Nov 25, Dec 9, Dec 23, Jan 6.
    private static let today = DayDate(yyyymmdd: 20_261_211)!
    private nonisolated static let biweekly = #"{"frequency":"weekly","interval":2,"start":"2026-11-25"}"#
    private nonisolated static let daily = #"{"frequency":"daily","start":"2026-12-01"}"#
    private nonisolated static let oneOff = #""2026-12-09""#
    private nonisolated static let endsDec9 =
        #"{"frequency":"weekly","interval":2,"start":"2026-11-25","endMode":"on_date","endDate":"2026-12-09"}"#
    private nonisolated static let firstAndThird =
        #"{"frequency":"monthly","start":"2026-12-01","patterns":[{"type":"day","value":1},{"type":"day","value":3}]}"#

    /// Every Saturday from Dec 5, moved off the weekend.
    private nonisolated static func saturdays(_ mode: String) -> String {
        #"{"frequency":"weekly","start":"2026-12-05","skipWeekend":true,"weekendSolveMode":"\#(mode)"}"#
    }

    private func makeDatabase(
        date: String, nextDate: Int, postsItself: Bool = false
    ) async throws -> (BudgetDatabase, URL) {
        let (db, url) = try await makeTestDatabase(
            TestSchema.core + [
                TestSchema.rules, TestSchema.schedules, TestSchema.schedulesNextDate,
                "INSERT INTO accounts (id, name) VALUES ('acct-1', 'Checking')",
            ]
        )
        try await db.dbQueueForTesting.write { conn in
            try conn.execute(sql: """
            INSERT INTO rules (id, conditions_op, conditions, actions) VALUES ('rule-1', 'and', ?, '[]')
            """, arguments: ["""
            [{"op":"is","field":"acct","value":"acct-1"},
             {"op":"is","field":"amount","value":-1500},
             {"op":"isapprox","field":"date","value":\(date)}]
            """])
            try conn.execute(sql: """
            INSERT INTO schedules (id, rule, posts_transaction, name) VALUES ('sched-1', 'rule-1', ?, 'Rent')
            """, arguments: [postsItself ? 1 : 0])
            try conn.execute(sql: """
            INSERT INTO schedules_next_date
                (id, schedule_id, local_next_date, local_next_date_ts, base_next_date, base_next_date_ts)
            VALUES ('nd-1', 'sched-1', ?, 1000, ?, 1000)
            """, arguments: [nextDate, nextDate])
        }
        return (db, url)
    }

    private func execute(_ db: BudgetDatabase, _ sql: String) async throws {
        try await db.dbQueueForTesting.write { try $0.execute(sql: sql) }
    }

    private func pay(_ db: BudgetDatabase, on date: Int, amount: Int = -1500) async throws {
        try await execute(db, """
        INSERT INTO transactions (id, acct, date, amount, schedule, tombstone)
        VALUES ('paid-\(date)', 'acct-1', \(date), \(amount), 'sched-1', 0)
        """)
    }

    private func loadSchedule(_ db: BudgetDatabase) async throws -> ScheduleSummary {
        try #require(await db.fetchSchedules().first)
    }

    private func nextDate(_ db: BudgetDatabase) async throws -> Int? {
        try await loadSchedule(db).nextDate?.yyyymmdd
    }

    private func status(_ db: BudgetDatabase, on day: DayDate) async throws -> ScheduleStatus {
        let schedule = try await loadSchedule(db)
        let paid = try await db.fetchPaidScheduleIds(for: [schedule], today: day)
        return ScheduleStatusCalculator.status(
            nextDate: schedule.nextDate, completed: schedule.completed,
            hasTransaction: paid.contains(schedule.id), upcomingLength: "14", today: day
        )
    }

    private func postedDates(_ db: BudgetDatabase) async throws -> [Int] {
        try await db.dbQueueForTesting.read {
            try Int.fetchAll($0, sql: "SELECT date FROM transactions WHERE tombstone = 0 ORDER BY date")
        }
    }

    /// CRDT messages written so far, so "nothing changed" also means nothing
    /// was queued for the user's other devices.
    private func messageCount(_ db: BudgetDatabase) async throws -> Int? {
        try await db.dbQueueForTesting.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM messages_crdt") }
    }

    /// One daily pass, with a fresh once-per-day gate.
    @discardableResult
    private func runDailyPass(_ db: BudgetDatabase, on day: DayDate) async throws -> Int {
        let suite = UUID().uuidString
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let client = try await makeTestSyncClient(database: db)
        let poster = SchedulePoster(database: db, actions: client, defaults: UserDefaults(suiteName: suite)!)
        return await poster.runIfNeeded(budgetId: "budget-1", today: day)
    }

    // MARK: - Posting by hand

    @Test func postingTheMissedDateBringsBackTheUpcomingOne() async throws {
        let (db, url) = try await makeDatabase(date: Self.biweekly, nextDate: 20_261_209)
        defer { cleanup(url) }
        let client = try await makeTestSyncClient(database: db)

        try await client.postScheduleTransaction(loadSchedule(db), today: false, currentDay: Self.today)

        #expect(try await postedDates(db) == [20_261_209])
        #expect(try await nextDate(db) == 20_261_223)
        #expect(try await status(db, on: Self.today) == .upcoming)

        // Deleting the transaction again doesn't move the date back (upstream).
        try await execute(db, "UPDATE transactions SET tombstone = 1")
        try await runDailyPass(db, on: Self.today)
        #expect(try await nextDate(db) == 20_261_223)
    }

    private nonisolated static let handPosts: [(String, Int, Bool, Int)] = [
        // Missed on Dec 9, posted with today's date.
        (biweekly, 20_261_209, true, 20_261_223),
        // Two missed: upstream goes to the first date from today, past Dec 9.
        (biweekly, 20_261_125, false, 20_261_223),
        // Posted early, with either date.
        (biweekly, 20_261_223, false, 20_270_106),
        (biweekly, 20_261_223, true, 20_270_106),
        // Daily: yesterday's leaves today's due, today's stays until tomorrow.
        (daily, 20_261_210, false, 20_261_211),
        (daily, 20_261_211, false, 20_261_211),
        // Nothing left to move to.
        (endsDec9, 20_261_209, false, 20_261_209),
        (oneOff, 20_261_209, false, 20_261_209),
    ]

    @Test(arguments: handPosts)
    func postingByHandMovesTheSchedule(date: String, from: Int, today: Bool, to: Int) async throws {
        let (db, url) = try await makeDatabase(date: date, nextDate: from)
        defer { cleanup(url) }
        let client = try await makeTestSyncClient(database: db)

        try await client.postScheduleTransaction(loadSchedule(db), today: today, currentDay: Self.today)

        #expect(try await postedDates(db) == [today ? 20_261_211 : from])
        #expect(try await nextDate(db) == to)
        #expect(try await loadSchedule(db).completed == false)
    }

    /// The second tap still holds the schedule as it was before the first.
    @Test(arguments: [(20_261_125, 20_261_223), (20_261_209, 20_261_223), (20_261_223, 20_270_106)])
    func postingTwiceMovesOnce(from: Int, to: Int) async throws {
        let (db, url) = try await makeDatabase(date: Self.biweekly, nextDate: from)
        defer { cleanup(url) }
        let client = try await makeTestSyncClient(database: db)
        let stale = try await loadSchedule(db)

        try await client.postScheduleTransaction(stale, today: false, currentDay: Self.today)
        try await client.postScheduleTransaction(stale, today: false, currentDay: Self.today)

        #expect(try await postedDates(db) == [from, from])
        #expect(try await nextDate(db) == to)
    }

    /// The date and amount were edited in the schedule form before posting.
    @Test func postingAfterAnEditUsesTheEditedDate() async throws {
        let (db, url) = try await makeDatabase(date: Self.biweekly, nextDate: 20_261_209)
        defer { cleanup(url) }
        try await execute(db, """
        UPDATE rules SET conditions = REPLACE(REPLACE(conditions, '2026-11-25', '2026-11-26'), '-1500', '-2000');
        UPDATE schedules_next_date SET base_next_date = 20261210, base_next_date_ts = 2000;
        """)
        let client = try await makeTestSyncClient(database: db)

        try await client.postScheduleTransaction(loadSchedule(db), today: false, currentDay: Self.today)

        #expect(try await postedDates(db) == [20_261_210])
        let amount = try await db.dbQueueForTesting.read { try Int.fetchOne($0, sql: "SELECT amount FROM transactions") }
        #expect(amount == -2000)
        #expect(try await nextDate(db) == 20_261_224)
    }

    // MARK: - Daily pass

    private nonisolated static let paidManual: [(String, Int, Int, Int, Int)] = [
        (biweekly, 20_261_209, 20_261_209, 20_261_211, 20_261_223),
        // Due and paid today: stays until tomorrow.
        (biweekly, 20_261_209, 20_261_209, 20_261_209, 20_261_209),
        (biweekly, 20_261_209, 20_261_209, 20_261_210, 20_261_223),
        // Two missed, the first one paid.
        (biweekly, 20_261_125, 20_261_125, 20_261_211, 20_261_223),
        // Paid two days early counts, as in the Paid badge; three doesn't.
        (biweekly, 20_261_209, 20_261_207, 20_261_211, 20_261_223),
        (biweekly, 20_261_209, 20_261_206, 20_261_211, 20_261_209),
        // The payment for the 1st must not pay the 3rd.
        (firstAndThird, 20_261_203, 20_261_201, 20_261_204, 20_261_203),
        (firstAndThird, 20_261_203, 20_261_203, 20_261_204, 20_270_101),
        // Saturday the 12th is due on Monday the 14th, also seen from the weekend.
        (saturdays("after"), 20_261_207, 20_261_207, 20_261_212, 20_261_214),
        (saturdays("after"), 20_261_207, 20_261_207, 20_261_213, 20_261_214),
        (saturdays("after"), 20_261_207, 20_261_207, 20_261_214, 20_261_214),
        (saturdays("after"), 20_261_207, 20_261_207, 20_261_215, 20_261_221),
        // Saturday the 12th was paid on Friday the 11th.
        (saturdays("before"), 20_261_211, 20_261_211, 20_261_212, 20_261_211),
        (saturdays("before"), 20_261_211, 20_261_211, 20_261_213, 20_261_218),
        (saturdays("before"), 20_261_204, 20_261_204, 20_261_212, 20_261_211),
        (saturdays("before"), 20_261_204, 20_261_204, 20_261_214, 20_261_218),
        (endsDec9, 20_261_209, 20_261_209, 20_261_211, 20_261_209),
        (oneOff, 20_261_209, 20_261_209, 20_261_211, 20_261_209),
    ]

    @Test(arguments: paidManual)
    func dailyPassMovesPaidManualSchedule(date: String, from: Int, paidOn: Int, day: Int, to: Int) async throws {
        let (db, url) = try await makeDatabase(date: date, nextDate: from)
        defer { cleanup(url) }
        // Linked by hand, so the amount may differ.
        try await pay(db, on: paidOn, amount: -1400)
        let today = try #require(DayDate(yyyymmdd: day))

        #expect(try await runDailyPass(db, on: today) == 0)

        #expect(try await nextDate(db) == to)
        #expect(try await postedDates(db) == [paidOn])

        // A second run the same day writes nothing.
        let messages = try await messageCount(db)
        try await runDailyPass(db, on: today)
        #expect(try await messageCount(db) == messages)
    }

    @Test(arguments: [
        "DELETE FROM transactions",
        "UPDATE transactions SET tombstone = 1",
        "UPDATE schedules SET completed = 1",
        "UPDATE accounts SET closed = 1",
    ])
    func dailyPassLeavesOtherSchedulesAlone(change: String) async throws {
        let (db, url) = try await makeDatabase(date: Self.biweekly, nextDate: 20_261_209)
        defer { cleanup(url) }
        try await pay(db, on: 20_261_209)
        try await execute(db, change)

        try await runDailyPass(db, on: Self.today)

        #expect(try await nextDate(db) == 20_261_209)
        #expect(try await messageCount(db) == 0)
    }

    /// A schedule that posts by itself still steps one date at a time, so the
    /// second missed date is posted rather than passed over.
    @Test func selfPostingScheduleStillPostsEveryMissedDate() async throws {
        let (db, url) = try await makeDatabase(date: Self.biweekly, nextDate: 20_261_125, postsItself: true)
        defer { cleanup(url) }
        let client = try await makeTestSyncClient(database: db)

        try await client.postScheduleTransaction(loadSchedule(db), today: false, currentDay: Self.today)
        #expect(try await nextDate(db) == 20_261_125)

        #expect(try await runDailyPass(db, on: Self.today) == 1)
        #expect(try await postedDates(db) == [20_261_125, 20_261_209])
        #expect(try await nextDate(db) == 20_261_223)
    }

    /// Posted early with today's date, it must not post itself again when the
    /// date comes.
    @Test func selfPostingSchedulePostedEarlyIsNotPostedAgain() async throws {
        let (db, url) = try await makeDatabase(date: Self.biweekly, nextDate: 20_261_223, postsItself: true)
        defer { cleanup(url) }
        let client = try await makeTestSyncClient(database: db)

        try await client.postScheduleTransaction(loadSchedule(db), today: true, currentDay: Self.today)

        #expect(try await nextDate(db) == 20_270_106)
        #expect(try await runDailyPass(db, on: Self.today.adding(days: 12)) == 0)
        #expect(try await postedDates(db) == [20_261_211])
    }
}
