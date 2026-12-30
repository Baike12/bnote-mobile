import DeviceActivity
import Foundation

/// Applies and clears the plan's shield at the block boundaries. The app is
/// not required to be running: DeviceActivity wakes this extension.
final class FocusDeviceActivityMonitor: DeviceActivityMonitor {
    override func intervalDidStart(for activity: DeviceActivityName) {
        let name = activity.rawValue
        if name.hasPrefix("bnote.schedule.") {
            FocusShield.applySchedule()
        } else if name.hasPrefix("bnote.session."),
                  let end = FocusShared.sessionEnd,
                  end > Date() {
            FocusShield.applySession()
        }
    }

    override func intervalDidEnd(for activity: DeviceActivityName) {
        let name = activity.rawValue
        if name.hasPrefix("bnote.schedule.") {
            FocusShield.clearSchedule()
        } else if name.hasPrefix("bnote.session.") {
            FocusShield.clearSession()
            FocusShared.clearSession()
        }
    }
}
