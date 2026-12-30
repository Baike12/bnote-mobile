import SwiftUI

/// Two rows of 24 hour cells. The same shape as the desktop plan: every hour
/// focuses unless it is marked as rest; each focused hour is 50 minutes of
/// focus followed by a 10 minute break.
struct FocusScheduleView: View {
    @EnvironmentObject private var focus: FocusStore
    @EnvironmentObject private var screenTime: FocusScreenTime

    private var days: [String] {
        FocusPlanMath.windowDays(now: Date())
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 6), count: 6)
    }

    var body: some View {
        List {
            Section {
                Toggle("按小时自动专注", isOn: Binding(
                    get: { focus.plan.enabled },
                    set: { focus.setPlanEnabled($0) }
                ))
                .disabled(focus.session != nil)

                if focus.session != nil {
                    Text("专注进行中，计划暂时只读；本次结束或退出后才能修改。")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            } footer: {
                Text("开启后每小时前 \(FocusPlanLimits.focusMinutes) 分钟专注，最后 \(FocusPlanLimits.breakMinutes) 分钟解锁。默认全部专注，点亮的小时是休息。")
            }

            ForEach(days, id: \.self) { key in
                Section {
                    grid(dayKey: key)
                } header: {
                    HStack {
                        Text(dayTitle(key))
                        Spacer()
                        Menu("批量") {
                            Button("这一行全专注") {
                                focus.setRest(dayKey: key, hours: [])
                            }
                            Button("这一行全休息") {
                                focus.setRest(dayKey: key, hours: Set(0..<24))
                            }
                        }
                        .font(.caption)
                        .disabled(focus.session != nil)
                    }
                }
            }

            Section {
                legend
                if needsLimitWarning {
                    Label(limitWarning, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                Text("系统级定时屏蔽按今天和明天滚动；打开 bnote 会续期。最多同时监控 \(FocusPlanLimits.maxMonitoredBlocks) 个时段。没有系统级屏蔽时，计划只会发本地提醒，不能自动锁住其他 App。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("专注计划")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func grid(dayKey: String) -> some View {
        let rest = FocusPlanMath.restHours(dayKey: dayKey, plan: focus.plan)
        return LazyVGrid(columns: columns, spacing: 6) {
            ForEach(0..<24, id: \.self) { hour in
                Button {
                    focus.toggleRest(dayKey: dayKey, hour: hour)
                } label: {
                    VStack(spacing: 2) {
                        Text(String(format: "%02d", hour))
                            .font(.caption.monospacedDigit())
                        Text(rest.contains(hour) ? "休" : "专")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(
                                rest.contains(hour)
                                    ? Color.orange.opacity(0.18)
                                    : Color.indigo.opacity(0.12)
                            )
                    )
                    .foregroundStyle(rest.contains(hour) ? Color.orange : Color.indigo)
                }
                .buttonStyle(.plain)
                .disabled(focus.session != nil)
                .accessibilityLabel("\(hour) 点，\(rest.contains(hour) ? "休息" : "专注")")
            }
        }
        .padding(.vertical, 4)
    }

    private var legend: some View {
        HStack(spacing: 16) {
            Label("专注", systemImage: "circle.fill")
                .foregroundStyle(.indigo)
            Label("休息", systemImage: "circle.fill")
                .foregroundStyle(.orange)
        }
        .font(.caption)
    }

    private var needsLimitWarning: Bool {
        guard screenTime.mode != .off else { return false }
        return focusHoursToday > FocusPlanLimits.maxMonitoredBlocks
    }

    private var focusHoursToday: Int {
        let key = FocusPlanMath.dayKey(Date())
        return FocusPlanMath.focusHours(dayKey: key, plan: focus.plan).count
    }

    private var limitWarning: String {
        "今天有 \(focusHoursToday) 个专注小时，超过系统监控上限 \(FocusPlanLimits.maxMonitoredBlocks) 个；多出来的时段只有应用内提醒。"
    }

    private func dayTitle(_ key: String) -> String {
        guard let date = FocusPlanMath.dayDate(key) else { return key }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let target = calendar.startOfDay(for: date)
        if target == today {
            return "今天 · \(FocusFormat.day(date))"
        }
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        if target == tomorrow {
            return "明天 · \(FocusFormat.day(date))"
        }
        return "\(FocusFormat.weekday(date)) · \(FocusFormat.day(date))"
    }
}
