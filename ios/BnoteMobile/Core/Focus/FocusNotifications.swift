import Foundation
import UserNotifications

/// Local notifications for a running session and for the plan's block
/// starts. Nothing here can start a session by itself: iOS does not let an
/// app run code at :00 while it is closed.
@MainActor
protocol FocusNotificationScheduling: AnyObject {
    func requestAuthorization() async
    func scheduleEnd(_ session: FocusSession)
    func cancelEnd()
    func rescheduleBlocks(_ plan: FocusPlan, now: Date) async
}

@MainActor
final class FocusNotifications: FocusNotificationScheduling {
    static let endIdentifier = "bnote.focus.end"
    static let blockPrefix = "bnote.focus.block."

    private let center = UNUserNotificationCenter.current()

    func requestAuthorization() async {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func scheduleEnd(_ session: FocusSession) {
        center.removePendingNotificationRequests(withIdentifiers: [Self.endIdentifier])
        let seconds = session.endsAt.timeIntervalSinceNow
        guard seconds > 0 else { return }

        let content = UNMutableNotificationContent()
        content.title = "专注完成"
        content.body = session.goal.isEmpty ? "这一轮专注到点了，休息一下。" : "「\(session.goal)」这一轮专注到点了。"
        content.sound = .default
        content.interruptionLevel = .active

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, seconds), repeats: false)
        let request = UNNotificationRequest(identifier: Self.endIdentifier, content: content, trigger: trigger)
        center.add(request)
    }

    func cancelEnd() {
        center.removePendingNotificationRequests(withIdentifiers: [Self.endIdentifier])
    }

    /// One notification per upcoming focus block, capped well below the
    /// system's 64-pending limit. Every schedule is one-shot: the plan covers
    /// today and tomorrow only, so a repeating trigger would leak yesterday's
    /// rest hours into next week.
    func rescheduleBlocks(_ plan: FocusPlan, now: Date) async {
        let center = self.center
        await center.removePendingNotificationRequests(withIdentifiers: await pendingBlockIdentifiers())
        guard plan.enabled else { return }
        guard await isAuthorized() else { return }

        for block in FocusPlanMath.nextBlocks(plan: plan, from: now, limit: 40) {
            let content = UNMutableNotificationContent()
            content.title = "专注时间"
            content.body = "现在是专注时段：\(FocusPlanLimits.focusMinutes) 分钟后休息。"
            content.sound = .default
            content.interruptionLevel = .active

            var components = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute],
                from: block.start
            )
            components.second = 0
            guard let fireDate = Calendar.current.date(from: components), fireDate > now else { continue }

            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
            let identifier = "\(Self.blockPrefix)\(block.dayKey).\(block.hour)"
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
            try? await center.add(request)
        }
    }

    private func pendingBlockIdentifiers() async -> [String] {
        await center.pendingNotificationRequests()
            .map(\.identifier)
            .filter { $0.hasPrefix(Self.blockPrefix) }
    }

    private func isAuthorized() async -> Bool {
        let settings = await center.notificationSettings()
        return settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }
}
