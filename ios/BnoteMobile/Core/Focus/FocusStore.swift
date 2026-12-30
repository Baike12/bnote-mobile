import Foundation
import UIKit

/// The screen-time side of a focus stretch. `FocusScreenTime` is the real
/// implementation; tests inject a stub that only records calls.
@MainActor
protocol FocusShielding: AnyObject {
    var mode: FocusShieldMode { get }
    var isAuthorized: Bool { get }
    func refreshAuthorization()
    func beginSession(_ session: FocusSession) throws
    func endSession()
    func clearSessionShield()
    func clearScheduleShield()
    func updateSchedule(plan: FocusPlan) async
}

@MainActor
protocol FocusLiveActivityControlling: AnyObject {
    func start(_ session: FocusSession)
    func end(_ session: FocusSession)
}

/// Single writer of the focus state: the tab, the immersive cover, the plan
/// editor and the restoration path all go through this object.
///
/// One stretch is one promise: no pause, no early end, and the only release
/// paths are the clock running out and `exit(reason:)`. The display, the
/// timeout check and the restart path are all derived from the absolute
/// `endsAt`, never from a decremented counter.
@MainActor
final class FocusStore: ObservableObject {
    @Published private(set) var session: FocusSession?
    @Published private(set) var plan: FocusPlan
    @Published private(set) var history: [FocusSession]
    @Published private(set) var now: Date
    /// A stretch that just finished while the app was in front. The immersive
    /// cover stays up until the user dismisses the result.
    @Published private(set) var completedSession: FocusSession?
    @Published private(set) var lastError: String?
    @Published private(set) var starting = false

    let screenTime: any FocusShielding

    /// True while the immersive cover must be up: a stretch is running, or a
    /// just-finished result is waiting to be acknowledged.
    var isImmersive: Bool {
        session != nil || completedSession != nil
    }

    private let notifications: any FocusNotificationScheduling
    private let liveActivity: any FocusLiveActivityControlling
    private let storage: FocusStorage
    private let calendar: Calendar
    private let clock: () -> Date
    private var ticker: Task<Void, Never>?
    private var exitedBlock: String?
    private var sceneIsActive = true

    init(
        clock: @escaping () -> Date = Date.init,
        calendar: Calendar = .current,
        storage: FocusStorage = FocusStorage(),
        screenTime: any FocusShielding = FocusScreenTime(),
        notifications: any FocusNotificationScheduling = FocusNotifications(),
        liveActivity: any FocusLiveActivityControlling = FocusLiveActivityController()
    ) {
        self.clock = clock
        self.calendar = calendar
        self.storage = storage
        self.screenTime = screenTime
        self.notifications = notifications
        self.liveActivity = liveActivity

        let moment = clock()
        let restored = storage.load()
        var history = Array(restored.history.suffix(FocusStats.historyLimit))
        var active: FocusSession?
        if var candidate = restored.session {
            if candidate.isActive && candidate.isExpired(now: moment) {
                // The stretch ran out while the app was closed: it finished at
                // `endsAt`, not when the app was opened again.
                candidate.outcome = .completed
                candidate.endedAt = candidate.endsAt
                history.append(candidate)
            } else if candidate.isActive {
                active = candidate
            }
        }

        let prunedPlan = FocusPlanMath.prune(restored.plan, now: moment, calendar: calendar)
        let today = FocusPlanMath.dayKey(moment, calendar: calendar)
        let exit = restored.exitedBlock.flatMap { block -> String? in
            block.hasPrefix(today) ? block : nil
        }

        self.session = active
        self.plan = prunedPlan
        self.history = history
        self.now = moment
        self.completedSession = nil
        self.exitedBlock = exit

        if active != nil { startTicker() }
        if active == nil || history.count != restored.history.count { persist() }
    }

    // MARK: - Lifecycle

    /// Called once after Face ID unlocks the app.
    func start() async {
        screenTime.refreshAuthorization()
        await resume()
        await reconcileSchedule()
    }

    private func resume() async {
        guard let current = session else {
            screenTime.clearSessionShield()
            await screenTime.updateSchedule(plan: plan)
            return
        }
        let moment = clock()
        if current.isExpired(now: moment) {
            var ended = current
            ended.outcome = .completed
            ended.endedAt = current.endsAt
            finish(ended, announce: false)
            return
        }

        now = moment
        startTicker()
        notifications.scheduleEnd(current)
        liveActivity.start(current)
        if screenTime.mode != .off {
            if screenTime.isAuthorized {
                do { try screenTime.beginSession(current) }
                catch { lastError = "系统级屏蔽没有恢复：\(error.localizedDescription)" }
            } else {
                lastError = "系统级屏蔽已关闭：Screen Time 权限不在了，本轮只剩应用内锁。"
            }
        }
        await screenTime.updateSchedule(plan: plan)
    }

    /// Scene phase from the root view. A backgrounded app does not tick; the
    /// return to the foreground settles the clock and the schedule.
    func setActive(_ active: Bool) {
        sceneIsActive = active
        guard active else { return }
        syncNow()
        Task {
            screenTime.refreshAuthorization()
            await reconcileSchedule()
        }
    }

    // MARK: - Starting and ending

    @discardableResult
    func start(minutes: Int, goal: String) async -> Bool {
        await begin(minutes: minutes, goal: goal, source: .manual, endsAt: nil)
    }

    /// The completion screen's "再来一轮". The previous result stays on screen
    /// while the new stretch is being armed, so the cover never blinks away
    /// between the two sessions.
    func restart(after previous: FocusSession) async {
        let ok = await begin(
            minutes: max(1, Int(previous.plannedSeconds / 60)),
            goal: previous.goal,
            source: .manual,
            endsAt: nil
        )
        if ok { completedSession = nil }
    }

    private func begin(
        minutes: Int,
        goal: String,
        source: FocusSession.Source,
        endsAt: Date?
    ) async -> Bool {
        guard !starting, session == nil else { return false }
        let moment = clock()
        let bounded = max(1, min(240, minutes))
        let end = endsAt ?? moment.addingTimeInterval(TimeInterval(bounded * 60))
        guard end > moment else { return false }

        if screenTime.mode != .off {
            guard screenTime.isAuthorized else {
                lastError = "系统级屏蔽还没有授权：先到「专注 → 系统级屏蔽」完成 Screen Time 授权。"
                return false
            }
            // A DeviceActivity monitor needs a usable interval; below this the
            // shield could outlive the session if the app is killed.
            guard end.timeIntervalSince(moment) >= 15 * 60 else {
                lastError = "开启系统级屏蔽后，专注时长至少 15 分钟。"
                return false
            }
        }

        let target = FocusSession(
            goal: goal.trimmingCharacters(in: .whitespacesAndNewlines),
            startedAt: moment,
            endsAt: end,
            source: source
        )

        starting = true
        defer { starting = false }

        if screenTime.mode != .off {
            do { try screenTime.beginSession(target) }
            catch {
                lastError = "系统级屏蔽没有生效：\(error.localizedDescription)"
                return false
            }
        }

        session = target
        now = moment
        persist()
        startTicker()
        notifications.scheduleEnd(target)
        liveActivity.start(target)
        await notifications.requestAuthorization()
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        return true
    }

    /// The only early release. Returns nil on success, or the validation /
    /// state problem to show under the editor.
    func exit(reason: String) -> String? {
        guard let current = session else { return "当前没有进行中的专注" }
        if let problem = FocusExitReason.validate(reason) { return problem }
        var ended = current
        ended.endedAt = clock()
        ended.outcome = .exited
        ended.exitReason = FocusExitReason.normalized(reason)

        if current.source == .scheduled {
            exitedBlock = blockID(for: current.startedAt)
            screenTime.clearScheduleShield()
        }
        finish(ended, announce: false)
        return nil
    }

    func dismissCompletion() {
        completedSession = nil
    }

    private func finish(_ ended: FocusSession, announce: Bool) {
        session = nil
        completedSession = announce ? ended : nil
        history.append(ended)
        if history.count > FocusStats.historyLimit {
            history.removeFirst(history.count - FocusStats.historyLimit)
        }
        persist()
        stopTicker()
        screenTime.endSession()
        if ended.source == .scheduled {
            // The plan's shield belongs to this hour; a finished scheduled
            // stretch releases it now instead of waiting for the monitor.
            screenTime.clearScheduleShield()
        }
        liveActivity.end(ended)
        notifications.cancelEnd()
        if announce {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
    }

    /// Only used by the foreground timer: completion is announced, an exit is
    /// not.
    private func completeAtEnd(_ current: FocusSession) {
        var ended = current
        ended.outcome = .completed
        ended.endedAt = current.endsAt
        finish(ended, announce: sceneIsActive)
    }

    // MARK: - Clock

    /// Reconcile after the app returned to the foreground or the system woke
    /// up: finish a due stretch, otherwise pull the display to the present.
    func syncNow() {
        now = clock()
        if let current = session, current.isExpired(now: now) {
            completeAtEnd(current)
        }
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    private func tick() {
        let moment = clock()
        if let current = session, current.isExpired(now: moment) {
            now = moment
            completeAtEnd(current)
            return
        }
        now = moment
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }

    // MARK: - Plan

    func setPlanEnabled(_ enabled: Bool) {
        guard session == nil else {
            lastError = "专注进行中不能修改计划。"
            return
        }
        plan.enabled = enabled
        persist()
        Task {
            await notifications.rescheduleBlocks(plan, now: clock())
            await screenTime.updateSchedule(plan: plan)
            if !enabled { screenTime.clearScheduleShield() }
        }
    }

    func toggleRest(dayKey: String, hour: Int) {
        guard session == nil else {
            lastError = "专注进行中不能修改计划。"
            return
        }
        guard hour >= 0, hour < 24 else { return }
        var hours = Set(plan.rest[dayKey] ?? [])
        if hours.contains(hour) { hours.remove(hour) } else { hours.insert(hour) }
        plan.rest[dayKey] = hours.sorted()
        if hours.isEmpty { plan.rest.removeValue(forKey: dayKey) }
        persist()
        Task {
            await notifications.rescheduleBlocks(plan, now: clock())
            await screenTime.updateSchedule(plan: plan)
        }
    }

    func setRest(dayKey: String, hours: Set<Int>) {
        guard session == nil else {
            lastError = "专注进行中不能修改计划。"
            return
        }
        let clean = Set(hours.filter { $0 >= 0 && $0 < 24 })
        if clean.isEmpty {
            plan.rest.removeValue(forKey: dayKey)
        } else {
            plan.rest[dayKey] = clean.sorted()
        }
        persist()
        Task {
            await notifications.rescheduleBlocks(plan, now: clock())
            await screenTime.updateSchedule(plan: plan)
        }
    }

    /// Re-derive the system monitors after the shield mode or the selection
    /// changed in the screen-time settings.
    func reapplyScreenTime() async {
        screenTime.refreshAuthorization()
        if screenTime.mode == .off {
            screenTime.clearSessionShield()
            screenTime.clearScheduleShield()
        } else if let current = session, screenTime.isAuthorized {
            try? screenTime.beginSession(current)
        }
        await screenTime.updateSchedule(plan: plan)
    }

    // MARK: - Scheduled blocks

    /// A running block is represented by a session, so the countdown and the
    /// "no early end" rule stay the same whether the stretch was pressed by
    /// hand or started by the plan. Without system-level shielding the app
    /// does not auto-start: nobody asked for an in-app lock at 09:00.
    private func reconcileSchedule() async {
        guard plan.enabled,
              screenTime.mode != .off,
              screenTime.isAuthorized,
              session == nil,
              completedSession == nil,
              let block = FocusPlanMath.activeBlock(plan: plan, now: clock(), calendar: calendar)
        else { return }
        let id = blockID(for: block.start)
        guard exitedBlock != id else { return }
        let remaining = block.end.timeIntervalSince(clock())
        guard remaining >= 60 else { return }
        _ = await begin(
            minutes: max(1, Int(remaining / 60)),
            goal: "定时专注",
            source: .scheduled,
            endsAt: block.end
        )
    }

    private func blockID(for date: Date) -> String {
        let key = FocusPlanMath.dayKey(date, calendar: calendar)
        let hour = calendar.component(.hour, from: date)
        return "\(key)-\(hour)"
    }

    // MARK: - Persistence

    func clearError() {
        lastError = nil
    }

    private func persist() {
        storage.save(
            FocusState(session: session, plan: plan, history: history, exitedBlock: exitedBlock)
        )
    }
}
