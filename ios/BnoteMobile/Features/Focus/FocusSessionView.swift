import SwiftUI
import UIKit

/// The exclusive surface. It is presented by the root view whenever a stretch
/// is running or a result is waiting to be dismissed, so switching tabs cannot
/// hide the session and a relaunch comes back into it.
struct FocusSessionView: View {
    @EnvironmentObject private var focus: FocusStore
    @State private var showExit = false
    @State private var restartError: String?

    var body: some View {
        ZStack {
            if let completed = focus.completedSession {
                completionView(completed)
            } else if let session = focus.session {
                FocusRunningView(session: session, showExit: $showExit)
            } else {
                Color.black.ignoresSafeArea()
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(true)
        .sheet(isPresented: $showExit) {
            FocusExitSheet()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .alert(
            "下一轮没有开始",
            isPresented: Binding(
                get: { restartError != nil },
                set: { if !$0 { restartError = nil } }
            )
        ) {
            Button("好", role: .cancel) { restartError = nil }
        } message: {
            Text(restartError ?? "")
        }
    }

    private func completionView(_ session: FocusSession) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.05, green: 0.09, blue: 0.22), .black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer()
                Image(systemName: "sun.horizon.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(.orange)
                Text("专注完成")
                    .font(.largeTitle.weight(.semibold))
                    .foregroundStyle(.white)
                Text("\(FocusFormat.minutes(session.focusedSeconds(now: focus.now))) 分钟")
                    .font(.system(size: 46, weight: .thin, design: .rounded))
                    .foregroundStyle(.white)
                if !session.goal.isEmpty {
                    Text(session.goal)
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                }
                Spacer()
                Button("收下") {
                    focus.dismissCompletion()
                }
                .buttonStyle(FocusPrimaryButtonStyle())

                Button("再来一轮") {
                    Task {
                        await focus.restart(after: session)
                        if focus.session == nil {
                            restartError = focus.lastError ?? "专注没有开始"
                        }
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.72))
                .padding(.bottom, 24)
            }
            .padding(32)
        }
    }
}

private struct FocusRunningView: View {
    let session: FocusSession
    @Binding var showExit: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = session.remaining(now: context.date)
            let progress = session.plannedSeconds > 0
                ? 1 - (remaining / session.plannedSeconds)
                : 0
            GeometryReader { geometry in
                ZStack(alignment: .bottom) {
                    LinearGradient(
                        colors: [
                            Color(red: 0.02, green: 0.03, blue: 0.09),
                            Color(red: 0.07, green: 0.06, blue: 0.20),
                            Color(red: 0.18, green: 0.09, blue: 0.30)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Color.indigo.opacity(0.85), Color.indigo.opacity(0)],
                                center: .center,
                                startRadius: 4,
                                endRadius: 220
                            )
                        )
                        .frame(width: 460, height: 460)
                        .offset(y: geometry.size.height * (0.42 - 0.34 * progress))
                        .blur(radius: 18)

                    VStack(spacing: 16) {
                        Spacer()
                        Text(session.goal.isEmpty ? "专注中" : session.goal)
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                        Text(FocusFormat.clock(remaining))
                            .font(.system(size: 80, weight: .ultraLight, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                            .accessibilityLabel("剩余 \(FocusFormat.clock(remaining))")
                        Text("已专注 \(FocusFormat.minutes(session.focusedSeconds(now: context.date))) / \(FocusFormat.minutes(session.plannedSeconds)) 分钟")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.55))
                        Spacer()
                        exitControl
                        Spacer().frame(height: 20)
                    }
                    .padding(28)
                }
                .ignoresSafeArea()
            }
        }
        .statusBarHidden(true)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private var exitControl: some View {
        VStack(spacing: 6) {
            Image(systemName: "lock.open")
                .font(.caption)
            Text("按住 3 秒退出")
                .font(.footnote.weight(.medium))
            Text("退出要写下 20 字理由")
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.35))
        }
        .foregroundStyle(.white.opacity(0.55))
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Capsule().fill(.white.opacity(0.08)))
        .contentShape(Capsule())
        .onLongPressGesture(minimumDuration: 3) {
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            showExit = true
        }
        .accessibilityLabel("按住三秒退出专注")
    }
}
