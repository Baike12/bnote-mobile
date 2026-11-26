import Foundation
import UIKit

/// Builds the three stores once and starts the network side after Face ID.
///
/// `CodeStore` is bound to `RemoteLink` before any connection exists, so the
/// very first event of a reconnection cannot land before an observer is there.
@MainActor
final class AppServices: ObservableObject {
    let todo: TodoStore
    let remote: RemoteLink
    let code: CodeStore
    private var started = false

    init() {
        let name = UIDevice.current.name
        self.todo = TodoStore(deviceName: name)
        self.remote = RemoteLink(deviceName: name)
        self.code = CodeStore()
    }

    func start() async {
        guard !started else { return }
        started = true
        // Keychain items are WhenUnlockedThisDeviceOnly, so the v1 → v2 reset
        // can only run here, after Face ID unlocked the device.
        LegacyMigration.runIfNeeded()
        code.bind(remote)
        remote.start()
        await todo.start()
    }
}
