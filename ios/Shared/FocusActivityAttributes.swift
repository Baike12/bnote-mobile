import ActivityKit
import Foundation

/// Shared between the app (which starts and ends the activity) and the widget
/// extension (which renders it). One type, two modules.
struct FocusActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var startedAt: Date
        var endsAt: Date
        var goal: String
    }

    var sessionID: String
}
