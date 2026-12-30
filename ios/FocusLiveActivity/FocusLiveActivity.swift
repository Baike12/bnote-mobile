import ActivityKit
import SwiftUI
import WidgetKit

@main
struct FocusWidgetBundle: WidgetBundle {
    var body: some Widget {
        FocusLiveActivity()
    }
}

struct FocusLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: FocusActivityAttributes.self) { context in
            LockScreenFocusView(state: context.state)
                .activityBackgroundTint(Color.black)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: "moon.stars.fill")
                        .foregroundStyle(.indigo)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    CountdownText(endsAt: context.state.endsAt)
                        .font(.title3.monospacedDigit().weight(.semibold))
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(spacing: 2) {
                        Text("bnote 专注中")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !context.state.goal.isEmpty {
                            Text(context.state.goal)
                                .font(.caption2)
                                .lineLimit(1)
                        }
                    }
                }
            } compactLeading: {
                Image(systemName: "moon.stars.fill")
                    .foregroundStyle(.indigo)
            } compactTrailing: {
                CountdownText(endsAt: context.state.endsAt)
                    .font(.caption.monospacedDigit())
                    .frame(maxWidth: 52)
            } minimal: {
                Image(systemName: "moon.stars.fill")
                    .foregroundStyle(.indigo)
            }
            .keylineTint(.indigo)
        }
    }
}

private struct LockScreenFocusView: View {
    let state: FocusActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "moon.stars.fill")
                .font(.system(size: 30))
                .foregroundStyle(.indigo)
            VStack(alignment: .leading, spacing: 4) {
                Text("bnote 专注中")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(state.goal.isEmpty ? "到点自动结束" : state.goal)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.7))
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            CountdownText(endsAt: state.endsAt)
                .font(.title2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding(16)
    }
}

/// `Text(timerInterval:)` counts down without waking the app; once the end
/// has passed it falls back to a static line because the range would be
/// invalid.
private struct CountdownText: View {
    let endsAt: Date

    var body: some View {
        if endsAt > .now {
            Text(timerInterval: Date.now...endsAt, countsDown: true)
                .multilineTextAlignment(.trailing)
        } else {
            Text("已完成")
        }
    }
}
