import SwiftUI

/// One base URL plus two independent keys: the remote key (Mac ↔ phone) and
/// the todo key (diary encryption). Nothing is paired with a QR code any more;
/// the Mac shows the remote key once and the user pastes it here.
///
/// Secrets are written only to the Keychain; the text fields start empty and
/// are cleared after saving, so a key is never kept in view or UserDefaults.
struct SettingsView: View {
    @EnvironmentObject private var remote: RemoteLink
    @EnvironmentObject private var todo: TodoStore

    @State private var baseField = ""
    @State private var remoteKeyField = ""
    @State private var remoteMessage: String?
    @State private var hasRemoteKey = false
    @State private var savingRemote = false

    @State private var todoKeyField = ""
    @State private var todoMessage: String?

    @State private var confirmClearKey = false

    var body: some View {
        List {
            remoteSection
            todoSection
            securitySection
        }
        .navigationTitle("设置")
        .task {
            baseField = ServerEndpoints.baseURL().absoluteString
            hasRemoteKey = KeychainStore.get(account: KeychainStore.Account.remoteKey) != nil
        }
        .confirmationDialog(
            "清除这台手机上的远程密钥？",
            isPresented: $confirmClearKey,
            titleVisibility: .visible
        ) {
            Button("清除远程密钥", role: .destructive) {
                remote.clearCredentials()
                hasRemoteKey = false
                remoteMessage = "远程密钥已清除"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后不再连接 Mac；Mac 上的远程密钥不变，重新粘贴即可恢复。")
        }
    }

    // MARK: - Remote

    private var remoteSection: some View {
        Section {
            HStack {
                Text("状态")
                Spacer()
                Text(remoteLabel)
                    .foregroundStyle(remote.status.isLive ? Color.green : Color.secondary)
            }
            TextField("服务基址", text: $baseField)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            SecureField(
                hasRemoteKey ? "远程密钥（已设置，粘贴新 key 可替换）" : "远程密钥",
                text: $remoteKeyField
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            Button {
                Task { await saveRemote() }
            } label: {
                if savingRemote {
                    ProgressView()
                } else {
                    Text("保存并连接")
                }
            }
            .disabled(savingRemote || baseField.trimmingCharacters(in: .whitespaces).isEmpty)
            if hasRemoteKey {
                Button("清除远程密钥", role: .destructive) {
                    confirmClearKey = true
                }
            }
            if let remoteMessage {
                Text(remoteMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text("不需要扫码：在 Mac 的「设置 → 远程访问」里复制远程密钥，粘贴到这里。待办与远程共用同一个服务基址。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("远程访问")
        }
    }

    private var remoteLabel: String {
        switch remote.status {
        case .unconfigured: return "未配置"
        case .connecting: return "连接中"
        case .macOffline: return "Mac 离线"
        case .live: return "已连接"
        case .reconnecting: return "重连中"
        case .authFailed: return "远程密钥不一致"
        case .failed(let reason): return reason
        }
    }

    private func saveRemote() async {
        savingRemote = true
        remoteMessage = nil
        defer { savingRemote = false }
        do {
            let base = try ServerEndpoints.normalize(baseField)
            _ = try ServerEndpoints.setBaseURL(base.absoluteString)
            if !remoteKeyField.isEmpty {
                let key = try ProtocolCrypto.parseKey(remoteKeyField)
                try KeychainStore.set(key, account: KeychainStore.Account.remoteKey)
                remoteKeyField = ""
            }
            remote.restart()
            todo.loadConfig()
            await todo.restartAfterConfigChange()
            hasRemoteKey = KeychainStore.get(account: KeychainStore.Account.remoteKey) != nil
            remoteMessage = hasRemoteKey ? "已保存，正在连接 Mac" : "服务基址已保存；还需要远程密钥"
        } catch {
            remoteMessage = error.localizedDescription
        }
    }

    // MARK: - Todo

    private var todoSection: some View {
        Section {
            LabeledContent("服务器", value: ServerEndpoints.todo(ServerEndpoints.baseURL()).absoluteString)
            SecureField("待办密钥", text: $todoKeyField)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button {
                Task { await saveTodo() }
            } label: {
                Text("保存并验证")
            }
            .disabled(todoKeyField.trimmingCharacters(in: .whitespaces).isEmpty)
            if let todoMessage {
                Text(todoMessage)
                    .font(.footnote)
                    .foregroundStyle(todo.unauthorized ? Color.red : Color.secondary)
            }
            if todo.configured {
                HStack {
                    Text("当前状态")
                    Spacer()
                    Text(todo.unauthorized ? "密钥失效" : "已配置")
                        .foregroundStyle(todo.unauthorized ? Color.red : Color.secondary)
                }
                Button("清除这台手机上的待办密钥", role: .destructive) {
                    KeychainStore.delete(account: KeychainStore.Account.todoKey)
                    todo.loadConfig()
                    todoMessage = "密钥已清除"
                }
            }
            Text("待办密钥独立于远程密钥：轮换远程密钥不会影响它。密钥只保存在 Keychain，服务器只存密文。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("待办")
        }
    }

    private func saveTodo() async {
        let key = todoKeyField.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let base = ServerEndpoints.baseURL()
        let material = TodoCrypto.keyMaterial(key)
        let api = TodoAPI(base: ServerEndpoints.todo(base), token: material.token)
        do {
            let ok = try await api.ping()
            guard ok else {
                todoMessage = "服务器拒绝了这把密钥（401）"
                return
            }
            try KeychainStore.setString(key, account: KeychainStore.Account.todoKey)
            todoKeyField = ""
            todoMessage = "验证通过，已保存"
            todo.loadConfig()
            await todo.restartAfterConfigChange()
        } catch {
            todoMessage = error.localizedDescription
        }
    }

    // MARK: - Security

    private var securitySection: some View {
        Section {
            LabeledContent("Face ID", value: "冷启动与后台 5 分钟后")
            LabeledContent("传输", value: "TLS（系统信任）+ 端到端加密")
            Text("Mac 离线时待办照常可用；远程显示「Mac 离线」，不会排队发送。远程密钥是唯一的远程凭证，泄漏或换机时在 Mac 上轮换，所有手机立即失效。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("安全")
        }
    }
}
