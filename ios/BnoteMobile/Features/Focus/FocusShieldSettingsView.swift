import FamilyControls
import SwiftUI

/// The Screen Time side: authorization, shield mode, the opaque selection and
/// the honest limits. Everything is disabled until the app is authorized;
/// without the Family Controls entitlement this page explains why.
struct FocusShieldSettingsView: View {
    @EnvironmentObject private var focus: FocusStore
    @EnvironmentObject private var screenTime: FocusScreenTime

    @State private var showPicker = false
    @State private var draft = FamilyActivitySelection()
    @State private var error: String?

    var body: some View {
        List {
            authorizationSection
            modeSection
            selectionSection
            scheduleSection
            limitsSection
        }
        .navigationTitle("系统级屏蔽")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            screenTime.refreshAuthorization()
        }
        .sheet(isPresented: $showPicker) {
            NavigationStack {
                FamilyActivityPicker(selection: $draft)
                    .navigationTitle("选择范围")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showPicker = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") {
                                screenTime.setSelection(draft)
                                showPicker = false
                                Task { await focus.reapplyScreenTime() }
                            }
                        }
                    }
            }
        }
        .alert(
            "系统级屏蔽",
            isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )
        ) {
            Button("好", role: .cancel) { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    // MARK: - Authorization

    private var authorizationSection: some View {
        Section {
            LabeledContent("Screen Time", value: authorizationText)
            if screenTime.isAuthorized {
                Label("已授权", systemImage: "checkmark.seal.fill")
                    .font(.footnote)
                    .foregroundStyle(.green)
            } else {
                Button("请求 Screen Time 授权") {
                    Task {
                        do {
                            try await screenTime.requestAuthorization()
                            await focus.reapplyScreenTime()
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }
            }
        } header: {
            Text("授权")
        } footer: {
            Text("系统级屏蔽使用 Apple Screen Time API。它需要付费 Apple Developer Program 的 Family Controls 权限；免费 7 天签名不支持。授权后，专注期间由系统在别的 App 上盖一层盾牌。")
        }
    }

    private var authorizationText: String {
        switch screenTime.authorization {
        case .notDetermined: return "未请求"
        case .denied: return "被拒绝"
        case .approved: return "已授权"
        @unknown default: return "未知"
        }
    }

    // MARK: - Mode

    private var modeSection: some View {
        Section {
            Picker("屏蔽方式", selection: Binding(
                get: { screenTime.mode },
                set: { newValue in
                    do {
                        try screenTime.setMode(newValue)
                        Task { await focus.reapplyScreenTime() }
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            )) {
                Text("关闭").tag(FocusShieldMode.off)
                Text("仅屏蔽所选应用").tag(FocusShieldMode.selected)
                Text("除白名单外全部屏蔽").tag(FocusShieldMode.everythingExceptAllowed)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } header: {
            Text("屏蔽方式")
        } footer: {
            Text("「仅屏蔽所选」对应轻禅：只挡住你挑的应用与网站。「除白名单外全部屏蔽」对应超禅：除了白名单，其他 App 都盖上盾牌。")
        }
    }

    // MARK: - Selection

    private var selectionSection: some View {
        Section {
            Button {
                draft = screenTime.selection
                showPicker = true
            } label: {
                HStack {
                    Text(screenTime.mode == .everythingExceptAllowed ? "选择白名单" : "选择要屏蔽的应用与网站")
                    Spacer()
                    Text("\(tokenCount) 项")
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(!screenTime.isAuthorized || screenTime.mode == .off)
        } header: {
            Text("范围")
        } footer: {
            if screenTime.mode == .everythingExceptAllowed {
                Text("白名单只支持逐个 App 放行；选中的分类不会进入白名单。白名单为空时，除 bnote 与系统 App 外的所有应用都会被屏蔽。网站默认也会全部被屏蔽，除非在「网站」里加入例外。")
            } else {
                Text("这里选中的应用、分类和网站会在专注期间被系统屏蔽。")
            }
        }
    }

    private var tokenCount: Int {
        screenTime.selection.applicationTokens.count
            + screenTime.selection.categoryTokens.count
            + screenTime.selection.webDomainTokens.count
    }

    // MARK: - Schedule

    private var scheduleSection: some View {
        Section {
            LabeledContent("小时计划", value: focus.plan.enabled ? "已开启" : "未开启")
            LabeledContent("系统监控", value: monitoredText)
            Button("重新应用计划") {
                Task { await focus.reapplyScreenTime() }
            }
            .disabled(!screenTime.isAuthorized || screenTime.mode == .off || !focus.plan.enabled)
            if let message = screenTime.lastError {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("定时屏蔽")
        } footer: {
            Text("计划开启后，系统会在每个专注时段开始时自动加盾、结束时自动解除，bnote 不需要在运行。系统最多同时监控 \(FocusPlanLimits.maxMonitoredBlocks) 个时段。")
        }
    }

    private var monitoredText: String {
        guard focus.plan.enabled, screenTime.mode != .off, screenTime.isAuthorized else {
            return "无"
        }
        let key = FocusPlanMath.dayKey(Date())
        let today = FocusPlanMath.focusHours(dayKey: key, plan: focus.plan).count
        return "\(min(today, FocusPlanLimits.maxMonitoredBlocks)) 个时段/今天"
    }

    // MARK: - Limits

    private var limitsSection: some View {
        Section {
            limitRow("无法阻止关闭 Screen Time 权限或卸载 bnote；解除后盾牌立刻消失。")
            limitRow("系统「设置」、电话和部分系统 App 不受屏蔽。")
            limitRow("通知不会被静音；要静音请在系统里手动开一个专注模式。")
            limitRow("定时屏蔽只覆盖今天和明天；打开 bnote 后续期。")
            limitRow("盾牌上的按钮只能回到主屏幕，iOS 18 不允许从盾牌打开 bnote。")
        } header: {
            Text("边界")
        } footer: {
            Text("这些是 Apple 的平台限制，不是本应用的取舍。")
        }
    }

    private func limitRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "minus")
                .font(.caption.weight(.bold))
                .foregroundStyle(.secondary)
                .padding(.top, 3)
            Text(text)
                .font(.footnote)
        }
    }
}
