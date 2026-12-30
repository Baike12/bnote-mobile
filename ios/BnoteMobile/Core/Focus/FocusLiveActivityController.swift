@preconcurrency import ActivityKit
import Foundation

/// Lock-screen and Dynamic Island countdown. The activity is optional: if the
/// user turned Live Activities off, the session still runs and the in-app
/// screen is still the truth.
@MainActor
final class FocusLiveActivityController: FocusLiveActivityControlling {
    private var current: Activity<FocusActivityAttributes>?

    func start(_ session: FocusSession) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attributes = FocusActivityAttributes(sessionID: session.id.uuidString)
        let state = FocusActivityAttributes.ContentState(
            startedAt: session.startedAt,
            endsAt: session.endsAt,
            goal: session.goal
        )
        let content = ActivityContent(state: state, staleDate: session.endsAt)
        Task {
            await endAll()
            current = try? Activity.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
        }
    }

    func end(_ session: FocusSession) {
        Task { await endAll() }
    }

    private func endAll() async {
        if let current {
            await current.end(nil, dismissalPolicy: .immediate)
            self.current = nil
        }
        for activity in Activity<FocusActivityAttributes>.activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }
}
