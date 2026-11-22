import SwiftUI
import VisionKit

/// Pairing, b-todo credentials, device management and the security summary.
///
/// Secrets are written only to the Keychain; the text fields start empty and
/// are cleared after saving, so the key is never kept in view or UserDefaults.
struct SettingsView: View {
    @EnvironmentObject private var remote: RemoteLink
    @EnvironmentObject private var todo: TodoStore
    @State private var showScanner = false
    @State private var pairLink = ""
    @State private var pairing = false
    @State private var pairError: String?

    @State private var serverField = ""
    @State private var keyField = ""
    @State private var todoMessage: String?

    @State private var devices: [DeviceItem] = []
    @State private var devicesError: String?

    @State private var confirmUnpair = false
    @State private var confirmRevoke: DeviceItem?

    struct DeviceItem: Identifiable, Equatable {
        let id: String
        let name: String
        let lastSeenAt: Int64?
        let revoked: Bool
    }

    var body: some View {
        List {
            remoteSection
            todoSection
            devicesSection
            securitySection
        }
        .navigationTitle("设置")
        .sheet(isPresented: $showScanner) {
            NavigationStack {
                Group {
                    if DataScannerViewController.isSupported {
                        QRScannerView { code in
                            showScanner = false
                            Task { await pair(code) }
                        }
                        .ignoresSafeArea()
                    } else {
                        ContentUnavailableView(
                            "这台设备不能扫描二维码",
                            systemImage: "camera",
                            description: Text("模拟器没有相机；请把配对链接粘贴到设置页的文本框。")
                        )
                    }
                }
                .navigationTitle("扫描配对二维码")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("取消") { showScanner = false }
                    }
                }
            }
        }
        .confirmationDialog("解除与 Mac 的配对？", isPresented: $confirmUnpair, titleVisibility: .visible) {
            Button("解除配对", role: .destructive) {
                remote.unpair()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这台手机将无法再连接 Mac；已下载的待办缓存仍可阅读。")
        }
        .confirmationDialog(
            "吊销设备 \(confirmRevoke?.name ?? "")？",
            isPresented: Binding(
                get: { confirmRevoke != nil },
                set: { if !$0 { confirmRevoke = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("吊销", role: .destructive) {
                if let device = confirmRevoke {
                    Task { await revoke(device) }
                }
                confirmRevoke = nil
            }
            Button("取消", role: .cancel) { confirmRevoke = nil }
        }
        .task {
            serverField = KeychainStore.string(account: KeychainStore.Account.todoServer)
                ?? "https://101.96.243.197/b-todo"
            await loadDevices()
        }
        .onChange(of: remote.status) { _, status in
            guard status.isLive else { return }
            Task { await loadDevices() }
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
            if remote.status != .unpaired {
                Button("解除配对", role: .destructive) {
                    confirmUnpair = true
                }
            } else {
                Button {
                    showScanner = true
                } label: {
                    Label("扫描配对二维码", systemImage: "qrcode.viewfinder")
                }
                TextField("或粘贴配对链接", text: $pairLink, axis: .vertical)
                    .font(.caption.monospaced())
                    .lineLimit(2...4)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    Task { await pair(pairLink) }
                } label: {
                    if pairing {
                        ProgressView()
                    } else {
                        Text("配对")
                    }
                }
                .disabled(pairing || pairLink.isEmpty)
            }
            if let pairError {
                Text(pairError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            Text("配对时 Mac 会弹出确认。二维码 5 分钟内有效，且只能使用一次。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("远程访问")
        }
    }

    private var remoteLabel: String {
        switch remote.status {
        case .unpaired: return "未配对"
        case .connecting: return "连接中"
        case .live: return "已连接"
        case .reconnecting: return "重连中"
        case .revoked: return "已被吊销"
        case .failed(let reason): return reason
        }
    }

    private func pair(_ text: String) async {
        guard !text.isEmpty else { return }
        pairing = true
        pairError = nil
        defer { pairing = false }
        do {
            try await remote.pair(qr: text)
            pairLink = ""
            // The host sends `todo.config` right after `pair_ok`; give that
            // request one round trip to land in the Keychain.
            try? await Task.sleep(nanoseconds: 800_000_000)
            todo.loadConfig()
            await todo.restartAfterConfigChange()
        } catch {
            pairError = error.localizedDescription
        }
    }

    // MARK: - Todo

    private var todoSection: some View {
        Section {
            TextField("服务器地址", text: $serverField)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            SecureField("密钥", text: $keyField)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button {
                Task { await saveTodo() }
            } label: {
                Text("保存并验证")
            }
            .disabled(serverField.isEmpty || keyField.isEmpty)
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
            Text("密钥只保存在 Keychain；服务器只存密文。密钥更换后历史密文无法解密，所以不要随意更换。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("待办（b-todo）")
        }
    }

    private func saveTodo() async {
        let server = serverField.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: server), url.scheme == "https" else {
            todoMessage = "服务器地址必须是 https://"
            return
        }
        let key = keyField.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let material = TodoCrypto.keyMaterial(key)
        let api = TodoAPI(base: url, token: material.token)
        do {
            let ok = try await api.ping()
            guard ok else {
                todoMessage = "服务器拒绝了这把密钥（401）"
                return
            }
            try KeychainStore.setString(server, account: KeychainStore.Account.todoServer)
            try KeychainStore.setString(key, account: KeychainStore.Account.todoKey)
            keyField = ""
            todoMessage = "验证通过，已保存"
            todo.loadConfig()
            await todo.restartAfterConfigChange()
        } catch {
            todoMessage = error.localizedDescription
        }
    }

    // MARK: - Devices

    private var devicesSection: some View {
        Section {
            if let devicesError {
                Text(devicesError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            ForEach(devices) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                        Text(device.id)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if device.revoked {
                        Text("已吊销")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Button("吊销", role: .destructive) {
                            confirmRevoke = device
                        }
                        .font(.caption)
                    }
                }
            }
            if devices.isEmpty && devicesError == nil {
                Text("连接 Mac 后显示已配对设备。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("设备")
        }
    }

    private func loadDevices() async {
        guard remote.status.isLive else {
            devices = []
            return
        }
        do {
            let result = try await remote.call("devices.list")
            devices = (result["devices"]?.arrayValue ?? []).compactMap { item in
                guard let id = item["deviceId"]?.stringValue else { return nil }
                return DeviceItem(
                    id: id,
                    name: item["name"]?.stringValue ?? "未知设备",
                    lastSeenAt: item["lastSeenAt"]?.doubleValue.map { Int64($0) },
                    revoked: item["revoked"]?.boolValue ?? false
                )
            }
            devicesError = nil
        } catch {
            devicesError = error.localizedDescription
        }
    }

    private func revoke(_ device: DeviceItem) async {
        do {
            _ = try await remote.call(
                "devices.revoke",
                .object(["deviceId": .string(device.id)])
            )
            await loadDevices()
        } catch {
            devicesError = error.localizedDescription
        }
    }

    // MARK: - Security

    private var securitySection: some View {
        Section {
            LabeledContent("Face ID", value: "冷启动与后台 5 分钟后")
            LabeledContent("传输", value: "TLS 固定 + 端到端加密")
            Text("Mac 上的模型密钥不会离开 Mac；中继只转发密文。设备吊销只切断远程代码与会话，已下发的待办密钥仍可读写——要彻底回收只能更换待办密钥。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("安全")
        }
    }
}
