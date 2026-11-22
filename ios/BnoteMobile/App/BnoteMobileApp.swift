import SwiftUI

@main
struct BnoteMobileApp: App {
    @StateObject private var lock = AppLock()
    @StateObject private var services = AppServices()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(lock)
                .environmentObject(services)
        }
    }
}
