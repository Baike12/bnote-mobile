import SwiftUI

/// The app shell: Face ID covers everything until the user is authenticated.
///
/// The tabs are the information architecture: today's todo, the Mac's coding
/// sessions, invest research over the Mac's local market data, and settings.
/// Native `TabView` and `NavigationStack` only; the app does not draw its own
/// navigation.
struct RootView: View {
    @EnvironmentObject private var lock: AppLock
    @EnvironmentObject private var services: AppServices
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if lock.unlocked {
                MainTabs()
            } else {
                LockView()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            lock.sceneChanged(phase)
        }
        .task {
            await lock.unlockIfNeeded()
        }
        .task(id: lock.unlocked) {
            guard lock.unlocked else { return }
            await services.start()
        }
    }
}

private struct LockView: View {
    @EnvironmentObject private var lock: AppLock

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.shield")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("bnote 已锁定")
                .font(.title3.weight(.semibold))
            if let error = lock.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Button("使用 Face ID 解锁") {
                Task { await lock.unlockIfNeeded() }
            }
            .buttonStyle(.borderedProminent)
        }
        .padding(32)
    }
}

private struct MainTabs: View {
    @EnvironmentObject private var services: AppServices
    /// Cold start lands on the Mac's coding session (the plan's information
    /// architecture); today's todo is one tap away in the switcher. Explicit,
    /// not left to TabView's restoration behavior.
    @State private var selection: TabId = .code

    private enum TabId: Hashable {
        case todo, code, invest, settings
    }

    var body: some View {
        TabView(selection: $selection) {
            Tab("待办", systemImage: "checklist", value: TabId.todo) {
                NavigationStack { TodoView() }
            }
            Tab("代码", systemImage: "chevron.left.forwardslash.chevron.right", value: TabId.code) {
                NavigationStack { CodeView() }
            }
            Tab("投资", systemImage: "chart.line.uptrend.xyaxis", value: TabId.invest) {
                NavigationStack { InvestView() }
            }
            Tab("设置", systemImage: "gearshape", value: TabId.settings) {
                NavigationStack { SettingsView() }
            }
        }
        .environmentObject(services.todo)
        .environmentObject(services.remote)
        .environmentObject(services.code)
        .environmentObject(services.invest)
    }
}
