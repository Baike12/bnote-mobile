import Charts
import SwiftUI

/// The fourth tab. Three jobs in one scroll: start a stretch, see the plan and
/// the data, and reach the Screen Time settings that turn "don't switch apps"
/// from a promise into a system shield.
struct FocusView: View {
    @EnvironmentObject private var focus: FocusStore
    @EnvironmentObject private var screenTime: FocusScreenTime

    @State private var preset: FocusPreset = .twentyFive
    @State private var customMinutes = 30
    @State private var goal = ""
    @State private var starting = false
    @State private var startError: String?

    private var minutes: Int {
        preset == .custom ? customMinutes : preset.rawValue
    }

    private var summary: FocusSummary {
        FocusStats.summarize(focus.history, now: focus.now)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let session = focus.session {
                    runningCard(session)
                } else {
                    startCard
                }
                statsCard
                planCard
                shieldCard
                historyCard
            }
            .padding(16)
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("专注")
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            "无法开始专注",
            isPresented: Binding(
                get: { startError != nil },
                set: { if !$0 { startError = nil } }
            )
        ) {
            Button("好", role: .cancel) { startError = nil }
        } message: {
            Text(startError ?? "")
        }
    }

    // MARK: - Start

    private var startCard: some View {
        FocusCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "moon.stars.fill")
                        .font(.title2)
                        .foregroundStyle(.indigo)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("开始专注")
                            .font(.headline)
                        Text("开始后不能暂停，只能到点或写下理由离开。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    ForEach(FocusPreset.allCases) { item in
                        Button {
                            preset = item
                        } label: {
                            Text(item.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(
                                    Capsule().fill(
                                        preset == item
                                            ? Color.indigo.opacity(0.16)
                                            : Color(.tertiarySystemFill)
                                    )
                                )
                                .foregroundStyle(preset == item ? Color.indigo : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                if preset == .custom {
                    Stepper(value: $customMinutes, in: 1...240) {
                        HStack {
                            Text("时长")
                            Spacer()
                            Text("\(customMinutes) 分钟")
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                TextField("这次要完成什么？（可选）", text: $goal)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(.tertiarySystemFill))
                    )

                Button {
                    startFocus()
                } label: {
                    HStack(spacing: 8) {
                        if starting { ProgressView().tint(.white) }
                        Text(starting ? "正在开始" : "开始 \(minutes) 分钟专注")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .foregroundStyle(.white)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color.indigo.gradient)
                    )
                }
                .buttonStyle(.plain)
                .disabled(starting)

                Text(startHint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var startHint: String {
        if screenTime.mode == .off {
            return "现在是应用内专注：bnote 会锁住自己，但挡不住你切到别的 App。"
        }
        if !screenTime.isAuthorized {
            return "系统级屏蔽还没有授权；现在开始只会锁住 bnote。"
        }
        return "开始后系统会屏蔽\(screenTime.mode == .selected ? "所选应用" : "除白名单外的应用")，到点自动解锁。"
    }

    private func startFocus() {
        guard !starting else { return }
        starting = true
        focus.clearError()
        Task {
            let ok = await focus.start(minutes: minutes, goal: goal)
            starting = false
            if ok {
                goal = ""
            } else {
                startError = focus.lastError ?? "专注没有开始"
            }
        }
    }

    // MARK: - Running

    private func runningCard(_ session: FocusSession) -> some View {
        FocusCard {
            VStack(alignment: .leading, spacing: 10) {
                Text("专注进行中")
                    .font(.headline)
                Text(session.goal.isEmpty ? "定时专注" : session.goal)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(FocusFormat.clock(session.remaining(now: context.date)))
                        .font(.system(size: 44, weight: .thin, design: .rounded).monospacedDigit())
                        .foregroundStyle(.indigo)
                }
                Text("到点自动结束；提前离开要写下理由。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Stats

    private var statsCard: some View {
        FocusCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("专注数据")
                    .font(.headline)
                HStack(spacing: 12) {
                    metric("今日", "\(summary.todayMinutes) 分钟")
                    metric("连续", "\(summary.streakDays) 天")
                    metric("完成率", "\(Int((summary.completionRate * 100).rounded()))%")
                }
                Chart(summary.days) { day in
                    BarMark(
                        x: .value("日期", day.date, unit: .day),
                        y: .value("分钟", day.minutes)
                    )
                    .foregroundStyle(Color.indigo.gradient)
                }
                .chartYAxis {
                    AxisMarks(position: .leading) { _ in
                        AxisGridLine()
                        AxisValueLabel()
                    }
                }
                .chartXAxis {
                    AxisMarks(values: .stride(by: .day, count: 1)) { value in
                        AxisValueLabel(format: .dateTime.weekday(.narrow))
                    }
                }
                .frame(height: 110)
            }
        }
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Plan

    private var planCard: some View {
        FocusCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("专注计划")
                        .font(.headline)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { focus.plan.enabled },
                        set: { focus.setPlanEnabled($0) }
                    ))
                    .labelsHidden()
                    .disabled(focus.session != nil)
                }
                Text(planSummary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                NavigationLink {
                    FocusScheduleView()
                } label: {
                    HStack {
                        Text("编辑小时计划")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    private var planSummary: String {
        guard focus.plan.enabled else {
            return "未开启：只做手动专注。开启后每小时前 50 分钟专注，最后 10 分钟休息。"
        }
        let key = FocusPlanMath.dayKey(focus.now)
        let count = FocusPlanMath.focusHours(dayKey: key, plan: focus.plan).count
        if let block = FocusPlanMath.activeBlock(plan: focus.plan, now: focus.now) {
            return "现在正在专注时段，到 \(FocusFormat.time(block.end)) 结束。今天还有 \(count) 个专注小时。"
        }
        if let next = FocusPlanMath.nextBlocks(plan: focus.plan, from: focus.now, limit: 1).first {
            return "今天 \(count) 个专注小时；下一段 \(FocusFormat.time(next.start))–\(FocusFormat.time(next.end))。"
        }
        return "今天 \(count) 个专注小时。"
    }

    // MARK: - Shield

    private var shieldCard: some View {
        NavigationLink {
            FocusShieldSettingsView()
        } label: {
            FocusCard {
                HStack(spacing: 12) {
                    Image(systemName: screenTime.mode == .off ? "iphone" : "lock.shield.fill")
                        .font(.title3)
                        .foregroundStyle(screenTime.mode == .off ? Color.secondary : Color.indigo)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(screenTime.mode == .off ? "应用内专注" : "系统级屏蔽")
                            .font(.headline)
                        Text(shieldSubtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private var shieldSubtitle: String {
        if !screenTime.isAuthorized {
            return "Screen Time 未授权；开启需要付费开发者账号的 Family Controls 权限。"
        }
        switch screenTime.mode {
        case .off:
            return "挡不住切到其他 App；可开启 Screen Time 屏蔽。"
        case .selected:
            return "专注时只屏蔽你选中的应用与网站。"
        case .everythingExceptAllowed:
            return "专注时除白名单外全部屏蔽；系统 App 与设置不受控制。"
        }
    }

    // MARK: - History

    private var historyCard: some View {
        FocusCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("最近专注")
                    .font(.headline)
                let recent = Array(focus.history.filter { $0.outcome != nil }.suffix(5).reversed())
                if recent.isEmpty {
                    Text("还没有完成的专注。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(recent) { session in
                        historyRow(session)
                    }
                }
            }
        }
    }

    private func historyRow(_ session: FocusSession) -> some View {
        HStack(spacing: 10) {
            Image(systemName: session.outcome == .completed ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(session.outcome == .completed ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.goal.isEmpty ? "专注" : session.goal)
                    .font(.subheadline)
                    .lineLimit(1)
                Text("\(FocusFormat.day(session.startedAt)) \(FocusFormat.time(session.startedAt))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(FocusFormat.minutes(session.focusedSeconds(now: focus.now))) 分钟")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private enum FocusPreset: Int, CaseIterable, Identifiable {
    case twentyFive = 25
    case fortyFive = 45
    case sixty = 60
    case custom = 0

    var id: Int { rawValue }

    var title: String {
        self == .custom ? "自定义" : "\(rawValue) 分钟"
    }
}
