import LocalAuthentication
import SwiftUI

/// Face ID gate: required on cold start and after five minutes in the
/// background. A failed or cancelled evaluation leaves `unlocked == false`, so
/// no session content is rendered behind the lock screen.
@MainActor
final class AppLock: ObservableObject {
    @Published private(set) var unlocked = false
    @Published private(set) var lastError: String?

    private let backgroundLimit: TimeInterval = 5 * 60
    private var backgroundedAt: Date?
    private var evaluating = false

    func unlockIfNeeded() async {
        guard !unlocked, !evaluating else { return }
        // An app-hosted test run cannot answer a Face ID or passcode prompt;
        // XCTest passes its configuration as a launch argument (and some
        // runners also set the environment variable).
        let process = ProcessInfo.processInfo
        if process.environment["XCTestConfigurationFilePath"] != nil
            || process.arguments.contains("-XCTestConfigurationFilePath") {
            unlocked = true
            return
        }
        evaluating = true
        defer { evaluating = false }

        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            // A phone without a passcode cannot satisfy the gate; refusing is
            // safer than silently showing the sessions.
            lastError = "请先在系统设置中启用 Face ID 或设备密码"
            return
        }
        do {
            let ok = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "解锁 bnote"
            )
            if ok {
                unlocked = true
                lastError = nil
            } else {
                lastError = "认证失败"
            }
        } catch {
            lastError = "认证失败"
        }
    }

    func lock() {
        unlocked = false
    }

    /// Scene changes from `RootView`; only a background stay longer than five
    /// minutes drops the unlock.
    func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            backgroundedAt = Date()
        case .active:
            if let since = backgroundedAt, Date().timeIntervalSince(since) >= backgroundLimit {
                unlocked = false
            }
            backgroundedAt = nil
            if !unlocked {
                Task { await unlockIfNeeded() }
            }
        default:
            break
        }
    }
}
