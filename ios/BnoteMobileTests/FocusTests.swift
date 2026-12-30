import XCTest
@testable import BnoteMobile

@MainActor
final class FocusTests: XCTestCase {
    // MARK: - Pure rules

    func testExitReasonRules() {
        XCTAssertNotNil(FocusExitReason.validate("太短了"))
        XCTAssertNotNil(FocusExitReason.validate(String(repeating: "啊", count: 30)))
        XCTAssertNotNil(FocusExitReason.validate("这是一个足够长的退出理由用来测试规则没有问题啊啊"))
        XCTAssertNil(FocusExitReason.validate("这是一个足够长的退出理由用来测试规则没有问题"))
        XCTAssertEqual(FocusExitReason.validate("  一二三四五六七八九十一二三四五六七八九十  "), nil)
        XCTAssertNotNil(FocusExitReason.validate("一二三四五六七八九十一二三四五六七八九 "))
    }

    func testPlanBlocksAndBreaks() throws {
        let calendar = testCalendar()
        let day = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 2)))
        let key = FocusPlanMath.dayKey(day, calendar: calendar)
        let plan = FocusPlan(enabled: true, rest: [key: [9]])

        XCTAssertNil(FocusPlanMath.block(dayKey: key, hour: 9, plan: plan, calendar: calendar))
        let block = try XCTUnwrap(FocusPlanMath.block(dayKey: key, hour: 10, plan: plan, calendar: calendar))
        XCTAssertEqual(block.end.timeIntervalSince(block.start), 50 * 60)

        let at831 = try XCTUnwrap(calendar.date(bySettingHour: 8, minute: 31, second: 0, of: day))
        XCTAssertEqual(FocusPlanMath.activeBlock(plan: plan, now: at831, calendar: calendar)?.hour, 8)
        let at855 = try XCTUnwrap(calendar.date(bySettingHour: 8, minute: 55, second: 0, of: day))
        XCTAssertNil(FocusPlanMath.activeBlock(plan: plan, now: at855, calendar: calendar))
    }

    func testNextBlocksSkipsRestAndCaps() throws {
        let calendar = testCalendar()
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 2, hour: 8, minute: 31)))
        let key = FocusPlanMath.dayKey(now, calendar: calendar)
        let plan = FocusPlan(enabled: true, rest: [key: [9]])
        let blocks = FocusPlanMath.nextBlocks(plan: plan, from: now, days: 1, limit: 3, calendar: calendar)
        XCTAssertEqual(blocks.map(\.hour), [8, 10, 11])
        XCTAssertEqual(blocks.count, 3)
    }

    func testStats() throws {
        let calendar = testCalendar()
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 3, day: 2, hour: 18)))
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: now))
        let sessions = [
            FocusSession(
                goal: "昨天",
                startedAt: try XCTUnwrap(calendar.date(bySettingHour: 9, minute: 0, second: 0, of: yesterday)),
                endsAt: try XCTUnwrap(calendar.date(bySettingHour: 9, minute: 25, second: 0, of: yesterday)),
                endedAt: try XCTUnwrap(calendar.date(bySettingHour: 9, minute: 25, second: 0, of: yesterday)),
                outcome: .completed
            ),
            FocusSession(
                goal: "今天",
                startedAt: try XCTUnwrap(calendar.date(bySettingHour: 10, minute: 0, second: 0, of: now)),
                endsAt: try XCTUnwrap(calendar.date(bySettingHour: 10, minute: 45, second: 0, of: now)),
                endedAt: try XCTUnwrap(calendar.date(bySettingHour: 10, minute: 45, second: 0, of: now)),
                outcome: .completed
            ),
            FocusSession(
                goal: "退出",
                startedAt: try XCTUnwrap(calendar.date(bySettingHour: 11, minute: 0, second: 0, of: now)),
                endsAt: try XCTUnwrap(calendar.date(bySettingHour: 11, minute: 25, second: 0, of: now)),
                endedAt: try XCTUnwrap(calendar.date(bySettingHour: 11, minute: 10, second: 0, of: now)),
                outcome: .exited
            )
        ]
        let summary = FocusStats.summarize(sessions, now: now, calendar: calendar)
        XCTAssertEqual(summary.todayMinutes, 55)
        XCTAssertEqual(summary.weekMinutes, 80)
        XCTAssertEqual(summary.completedCount, 2)
        XCTAssertEqual(summary.totalCount, 3)
        XCTAssertEqual(summary.streakDays, 2)
        XCTAssertEqual(summary.days.count, 7)
        XCTAssertEqual(summary.completionRate, 2.0 / 3.0, accuracy: 0.0001)
    }

    // MARK: - Store

    func testStartCreatesSessionAndCallsShield() async {
        let (store, box, shield, notes, live, dir) = make(mode: .selected)
        defer { cleanup(dir) }

        let ok = await store.start(minutes: 25, goal: "写报告")
        XCTAssertTrue(ok)
        XCTAssertEqual(store.session?.goal, "写报告")
        XCTAssertEqual(store.session?.endsAt, box.now.addingTimeInterval(25 * 60))
        XCTAssertEqual(shield.begun.count, 1)
        XCTAssertEqual(notes.endScheduled, 1)
        XCTAssertEqual(live.started, 1)
        XCTAssertTrue(store.isImmersive)
    }

    func testExitRequiresReasonAndRecordsHistory() async {
        let (store, box, shield, notes, live, dir) = make(mode: .selected)
        defer { cleanup(dir) }
        _ = await store.start(minutes: 25, goal: "写报告")
        box.now = box.now.addingTimeInterval(5 * 60)

        XCTAssertNotNil(store.exit(reason: "太短了"))
        XCTAssertNotNil(store.session)

        let reason = "这是一个足够长的退出理由用来测试规则没有问题"
        XCTAssertNil(store.exit(reason: reason))
        XCTAssertNil(store.session)
        XCTAssertEqual(store.history.last?.outcome, .exited)
        XCTAssertEqual(store.history.last?.exitReason, reason)
        XCTAssertEqual(shield.endCount, 1)
        XCTAssertEqual(notes.cancelled, 1)
        XCTAssertEqual(live.ended, 1)
        XCTAssertFalse(store.isImmersive)
    }

    func testCompletionAnnouncesAtEnd() async {
        let (store, box, shield, notes, live, dir) = make(mode: .selected)
        defer { cleanup(dir) }
        _ = await store.start(minutes: 25, goal: "写报告")
        box.now = box.now.addingTimeInterval(25 * 60)

        store.setActive(true)
        XCTAssertNil(store.session)
        XCTAssertEqual(store.completedSession?.outcome, .completed)
        XCTAssertEqual(store.completedSession?.endedAt, store.completedSession?.endsAt)
        XCTAssertEqual(store.history.last?.outcome, .completed)
        XCTAssertEqual(shield.endCount, 1)
        XCTAssertEqual(notes.cancelled, 1)
        XCTAssertEqual(live.ended, 1)
    }

    func testShieldModeRequiresFifteenMinutes() async {
        let (store, _, shield, _, _, dir) = make(mode: .selected, authorized: true)
        defer { cleanup(dir) }

        let refused = await store.start(minutes: 10, goal: "")
        XCTAssertFalse(refused)
        XCTAssertTrue(store.lastError?.contains("15") == true)
        XCTAssertTrue(shield.begun.isEmpty)

        let (offStore, _, _, _, _, offDir) = make(mode: .off)
        defer { cleanup(offDir) }
        let shortStarted = await offStore.start(minutes: 10, goal: "")
        XCTAssertTrue(shortStarted)
    }

    func testUnauthorizedShieldRefusesStart() async {
        let (store, _, shield, _, _, dir) = make(mode: .selected, authorized: false)
        defer { cleanup(dir) }
        let started = await store.start(minutes: 25, goal: "")
        XCTAssertFalse(started)
        XCTAssertTrue(shield.begun.isEmpty)
        XCTAssertTrue(store.lastError?.contains("授权") == true)
    }

    func testRestoreActiveSession() async throws {
        let box = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let session = FocusSession(
            goal: "恢复",
            startedAt: box.now.addingTimeInterval(-300),
            endsAt: box.now.addingTimeInterval(1200),
            source: .manual
        )
        let dir = tempDirectory()
        defer { cleanup(dir) }
        FocusStorage(directory: dir).save(FocusState(session: session, plan: FocusPlan(), history: []))

        let shield = StubShield(mode: .selected)
        let notes = StubNotifications()
        let live = StubLiveActivity()
        let store = FocusStore(
            clock: { box.now },
            calendar: testCalendar(),
            storage: FocusStorage(directory: dir),
            screenTime: shield,
            notifications: notes,
            liveActivity: live
        )
        XCTAssertEqual(store.session?.id, session.id)

        await store.start()
        XCTAssertEqual(shield.begun.count, 1)
        XCTAssertEqual(notes.endScheduled, 1)
        XCTAssertEqual(live.started, 1)
    }

    func testRestoreExpiredSessionCompletesSilently() throws {
        let box = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let past = box.now.addingTimeInterval(-600)
        let session = FocusSession(
            goal: "过期",
            startedAt: past.addingTimeInterval(-1500),
            endsAt: past,
            source: .manual
        )
        let dir = tempDirectory()
        defer { cleanup(dir) }
        FocusStorage(directory: dir).save(FocusState(session: session, plan: FocusPlan(), history: []))

        let store = FocusStore(
            clock: { box.now },
            calendar: testCalendar(),
            storage: FocusStorage(directory: dir),
            screenTime: StubShield(mode: .off),
            notifications: StubNotifications(),
            liveActivity: StubLiveActivity()
        )
        XCTAssertNil(store.session)
        XCTAssertNil(store.completedSession)
        XCTAssertEqual(store.history.last?.outcome, .completed)
        XCTAssertEqual(store.history.last?.endedAt, past)
    }

    func testPlanChangesReachShieldAndNotifications() async throws {
        let (store, _, shield, notes, _, dir) = make(mode: .selected)
        defer { cleanup(dir) }
        let key = FocusPlanMath.dayKey(Date(), calendar: testCalendar())

        store.setPlanEnabled(true)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(notes.blocksScheduled, 1)
        XCTAssertEqual(shield.scheduleUpdates.last?.enabled, true)

        store.toggleRest(dayKey: key, hour: 9)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(store.plan.rest[key], [9])
        XCTAssertEqual(shield.scheduleUpdates.last?.rest[key], [9])

        store.toggleRest(dayKey: key, hour: 9)
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertNil(store.plan.rest[key])
    }

    func testPersistenceRoundTrip() async throws {
        let (store, _, _, _, _, dir) = make(mode: .off)
        defer { cleanup(dir) }
        _ = await store.start(minutes: 25, goal: "持久化")
        let saved = FocusStorage(directory: dir).load()
        XCTAssertEqual(saved.session?.goal, "持久化")
    }

    // MARK: - Fixtures

    private func make(
        mode: FocusShieldMode,
        authorized: Bool = true
    ) -> (FocusStore, ClockBox, StubShield, StubNotifications, StubLiveActivity, URL) {
        let box = ClockBox(Date(timeIntervalSince1970: 1_800_000_000))
        let dir = tempDirectory()
        let shield = StubShield(mode: mode, authorized: authorized)
        let notes = StubNotifications()
        let live = StubLiveActivity()
        let store = FocusStore(
            clock: { box.now },
            calendar: testCalendar(),
            storage: FocusStorage(directory: dir),
            screenTime: shield,
            notifications: notes,
            liveActivity: live
        )
        return (store, box, shield, notes, live, dir)
    }

    private func testCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 8 * 3600) ?? .current
        return calendar
    }

    private func tempDirectory() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("focus-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cleanup(_ dir: URL) {
        try? FileManager.default.removeItem(at: dir)
    }
}

private final class ClockBox {
    var now: Date

    init(_ now: Date) {
        self.now = now
    }
}

@MainActor
private final class StubShield: FocusShielding {
    var mode: FocusShieldMode
    var isAuthorized: Bool
    var begun: [FocusSession] = []
    var endCount = 0
    var clearSessionCount = 0
    var clearScheduleCount = 0
    var scheduleUpdates: [FocusPlan] = []

    init(mode: FocusShieldMode, authorized: Bool = true) {
        self.mode = mode
        self.isAuthorized = authorized
    }

    func refreshAuthorization() {}

    func beginSession(_ session: FocusSession) throws {
        begun.append(session)
    }

    func endSession() { endCount += 1 }
    func clearSessionShield() { clearSessionCount += 1 }
    func clearScheduleShield() { clearScheduleCount += 1 }

    func updateSchedule(plan: FocusPlan) async {
        scheduleUpdates.append(plan)
    }
}

@MainActor
private final class StubNotifications: FocusNotificationScheduling {
    var authorizationRequests = 0
    var endScheduled = 0
    var cancelled = 0
    var blocksScheduled = 0

    func requestAuthorization() async { authorizationRequests += 1 }
    func scheduleEnd(_ session: FocusSession) { endScheduled += 1 }
    func cancelEnd() { cancelled += 1 }

    func rescheduleBlocks(_ plan: FocusPlan, now: Date) async {
        blocksScheduled += 1
    }
}

@MainActor
private final class StubLiveActivity: FocusLiveActivityControlling {
    var started = 0
    var ended = 0

    func start(_ session: FocusSession) { started += 1 }
    func end(_ session: FocusSession) { ended += 1 }
}
