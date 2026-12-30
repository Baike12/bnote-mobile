import DeviceActivity
import FamilyControls
import Foundation
import ManagedSettings

enum FocusScreenTimeError: LocalizedError {
    case notAuthorized
    case monitor(String)

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "Screen Time 尚未授权，系统级屏蔽不会生效。"
        case .monitor(let reason):
            return reason
        }
    }
}

/// The app-side owner of Screen Time: authorization, the opaque selection,
/// the two shield stores and the DeviceActivity monitors.
///
/// Every entry point is guarded by authorization. Without the Family
/// Controls entitlement (a free personal team) `AuthorizationCenter` never
/// reports `.approved`, so the app degrades to the in-app focus session and
/// never leaves a shield behind.
@MainActor
final class FocusScreenTime: ObservableObject, FocusShielding {
    @Published private(set) var authorization: AuthorizationStatus
    @Published private(set) var mode: FocusShieldMode
    @Published private(set) var selection: FamilyActivitySelection
    @Published private(set) var lastError: String?

    private let center = DeviceActivityCenter()
    private let sessionPrefix = "bnote.session."
    private let schedulePrefix = "bnote.schedule."

    init() {
        self.authorization = AuthorizationCenter.shared.authorizationStatus
        self.mode = FocusShared.mode
        self.selection = FocusShared.selection
    }

    var isAuthorized: Bool {
        authorization == .approved
    }

    func refreshAuthorization() {
        authorization = AuthorizationCenter.shared.authorizationStatus
    }

    func requestAuthorization() async throws {
        try await AuthorizationCenter.shared.requestAuthorization(for: .individual)
        refreshAuthorization()
        guard isAuthorized else {
            throw FocusScreenTimeError.notAuthorized
        }
    }

    func setMode(_ newMode: FocusShieldMode) throws {
        if newMode != .off, !isAuthorized {
            throw FocusScreenTimeError.notAuthorized
        }
        mode = newMode
        FocusShared.mode = newMode
        if newMode == .off {
            clearSessionShield()
            clearScheduleShield()
            stopAll()
        }
    }

    func setSelection(_ newSelection: FamilyActivitySelection) {
        selection = newSelection
        FocusShared.selection = newSelection
    }

    // MARK: - Session

    func beginSession(_ session: FocusSession) throws {
        guard isAuthorized, mode != .off else {
            throw FocusScreenTimeError.notAuthorized
        }
        FocusShared.mode = mode
        FocusShared.selection = selection
        FocusShared.sessionEnd = session.endsAt
        FocusShared.sessionID = session.id.uuidString
        FocusShield.applySession()

        do {
            try startSessionMonitor(session)
        } catch {
            FocusShield.clearSession()
            FocusShared.clearSession()
            throw error
        }
    }

    func endSession() {
        FocusShield.clearSession()
        FocusShared.clearSession()
        stopMonitors(prefix: sessionPrefix)
    }

    func clearSessionShield() {
        endSession()
    }

    func clearScheduleShield() {
        FocusShield.clearSchedule()
    }

    // MARK: - Plan

    /// Translate the next focus blocks into one-shot DeviceActivity
    /// monitors. One-shot rather than daily-repeating because the plan carries
    /// per-date rest exceptions for today and tomorrow; a repeating trigger
    /// would apply today's exceptions to every following day.
    ///
    /// The system caps how many activities may be monitored, so only the next
    /// `maxMonitoredBlocks` windows are scheduled. Opening the app refreshes
    /// the window; without the app the plan eventually runs out of horizon.
    func updateSchedule(plan: FocusPlan) async {
        FocusShared.planEnabled = plan.enabled
        FocusShared.mode = mode
        FocusShared.selection = selection
        stopMonitors(prefix: schedulePrefix)
        FocusShield.clearSchedule()

        guard mode != .off, plan.enabled, isAuthorized else { return }
        let now = Date()
        let calendar = Calendar.current
        let blocks = FocusPlanMath.nextBlocks(plan: plan, from: now, calendar: calendar)

        for block in blocks {
            let start = max(block.start, now.addingTimeInterval(2))
            guard block.end.timeIntervalSince(start) >= 15 * 60 else { continue }
            var startParts = calendar.dateComponents(
                [.year, .month, .day, .hour, .minute, .second],
                from: start
            )
            startParts.second = (startParts.second ?? 0)
            let endParts = calendar.dateComponents(
                [.year, .month, .day, .hour, .minute, .second],
                from: block.end
            )
            let schedule = DeviceActivitySchedule(
                intervalStart: startParts,
                intervalEnd: endParts,
                repeats: false
            )
            let name = DeviceActivityName("\(schedulePrefix)\(Int(block.start.timeIntervalSince1970))")
            do {
                try center.startMonitoring(name, during: schedule)
            } catch let error as DeviceActivityCenter.MonitoringError {
                if error == .excessiveActivities {
                    lastError = "系统最多同时监控 \(FocusPlanLimits.maxMonitoredBlocks) 个时段，后面的时段没有系统屏蔽；请在计划里多留几个休息小时。"
                    break
                }
                lastError = monitorMessage(error)
                break
            } catch {
                lastError = error.localizedDescription
                break
            }
        }

        // A block that is already running has no start event left to fire;
        // apply its shield now so the current hour matches the plan.
        if let active = FocusPlanMath.activeBlock(plan: plan, now: now, calendar: calendar),
           active.end.timeIntervalSince(now) >= 15 * 60 {
            FocusShield.applySchedule()
        }
    }

    // MARK: - Monitors

    private func startSessionMonitor(_ session: FocusSession) throws {
        let calendar = Calendar.current
        let start = Date().addingTimeInterval(2)
        let startParts = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: start
        )
        let endParts = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: session.endsAt
        )
        guard let startDate = calendar.date(from: startParts), startDate < session.endsAt else {
            throw FocusScreenTimeError.monitor("专注的结束时间已经过了。")
        }
        let schedule = DeviceActivitySchedule(
            intervalStart: startParts,
            intervalEnd: endParts,
            repeats: false
        )
        let name = DeviceActivityName("\(sessionPrefix)\(session.id.uuidString)")

        do {
            try center.startMonitoring(name, during: schedule)
        } catch let error as DeviceActivityCenter.MonitoringError where error == .excessiveActivities {
            // The plan may be holding every slot. The manual stretch wins;
            // the plan is re-applied by the next foreground reconciliation.
            stopMonitors(prefix: schedulePrefix)
            do {
                try center.startMonitoring(name, during: schedule)
            } catch let retry as DeviceActivityCenter.MonitoringError {
                throw FocusScreenTimeError.monitor(monitorMessage(retry))
            }
        } catch let error as DeviceActivityCenter.MonitoringError {
            throw FocusScreenTimeError.monitor(monitorMessage(error))
        }
    }

    private func stopMonitors(prefix: String) {
        let names = center.activities.filter { $0.rawValue.hasPrefix(prefix) }
        guard !names.isEmpty else { return }
        center.stopMonitoring(names)
    }

    private func stopAll() {
        stopMonitors(prefix: sessionPrefix)
        stopMonitors(prefix: schedulePrefix)
    }

    private func monitorMessage(_ error: DeviceActivityCenter.MonitoringError) -> String {
        switch error {
        case .unauthorized:
            return "Screen Time 未授权，系统级屏蔽没有启动。"
        case .intervalTooShort:
            return "这段专注剩余时间太短，系统级屏蔽至少需要 15 分钟。"
        case .intervalTooLong:
            return "这个时段太长，系统无法监控。"
        case .invalidDateComponents:
            return "这个时段的日期无效，系统无法监控。"
        case .excessiveActivities:
            return "系统监控的时段数量已达上限。"
        @unknown default:
            return "系统级屏蔽没有启动。"
        }
    }
}
