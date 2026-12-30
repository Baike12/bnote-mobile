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
                    .environmentObject(services.focus)
                    .environmentObject(services.screenTime)
                    .fullScreenCover(
                        isPresented: Binding(
                            get: { services.focus.isImmersive },
                            set: { _ in }
                        )
                    ) {
                        FocusSessionView()
                            .environmentObject(services.focus)
                    }
            } else {
                LockView()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            lock.sceneChanged(phase)
            // The reveal clock pauses off-screen; publish the queued tail now
            // so the model is complete the moment the app is backgrounded.
            if phase != .active {
                services.code.flushStream()
                services.invest.flushStream()
            }
            services.focus.setActive(phase == .active)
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
        case todo, focus, code, invest, settings
    }

    var body: some View {
        TabView(selection: $selection) {
            Tab("待办", systemImage: "checkmark.circle", value: TabId.todo) {
                NavigationStack { TodoView() }
            }
            Tab("专注", systemImage: "moon.stars", value: TabId.focus) {
                NavigationStack { FocusView() }
            }
            Tab("代码", systemImage: "terminal", value: TabId.code) {
                NavigationStack { CodeView() }
            }
            Tab("投资", systemImage: "chart.line.uptrend.xyaxis.circle", value: TabId.invest) {
                NavigationStack { InvestView() }
            }
            Tab("设置", systemImage: "gearshape", value: TabId.settings) {
                NavigationStack { SettingsView() }
            }
        }
        .environmentObject(services.todo)
        .environmentObject(services.remote)
        .environment(services.code)
        .environment(services.invest)
        .environmentObject(services.focus)
        .environmentObject(services.screenTime)
    }
}
