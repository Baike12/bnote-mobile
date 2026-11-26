import Foundation

/// One base URL per device. `/todo` and `/relay/ws` are derived from it; the
/// user never types the service paths separately (`protocol/v2.md` §8.1).
enum ServerEndpoints {
    static let defaultsKey = "bnote.baseURL"
    static let defaultBase = "https://realbaike.tech/bnote"

    enum EndpointError: LocalizedError, Equatable {
        case invalid(String)

        var errorDescription: String? {
            switch self {
            case .invalid(let detail): return detail
            }
        }
    }

    /// The stored base URL, or the default when nothing valid is stored.
    static func baseURL() -> URL {
        if let raw = UserDefaults.standard.string(forKey: defaultsKey),
           let url = try? normalize(raw) {
            return url
        }
        return URL(string: defaultBase) ?? URL(fileURLWithPath: "/")
    }

    static func setBaseURL(_ raw: String) throws -> URL {
        let url = try normalize(raw)
        UserDefaults.standard.set(url.absoluteString, forKey: defaultsKey)
        return url
    }

    /// Same rules as the Mac (`remote/settings.rs::normalize_base_url`).
    static func normalize(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw EndpointError.invalid("服务地址不能为空")
        }
        guard let components = URLComponents(string: trimmed) else {
            throw EndpointError.invalid("服务地址格式不正确")
        }
        guard components.user == nil, components.password == nil else {
            throw EndpointError.invalid("服务地址不能带用户名或密码")
        }
        guard components.query == nil, components.fragment == nil else {
            throw EndpointError.invalid("服务地址不能带查询参数或片段")
        }
        guard let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty
        else {
            throw EndpointError.invalid("服务地址缺少主机名")
        }
        let local = host == "localhost" || host == "127.0.0.1"
        guard scheme == "https" || (scheme == "http" && local) else {
            throw EndpointError.invalid("服务地址必须以 https:// 开头")
        }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        guard !path.hasSuffix("/todo"), !path.hasSuffix("/relay") else {
            throw EndpointError.invalid("服务地址只填到前缀，不要带 /todo 或 /relay")
        }
        var normalized = components
        normalized.scheme = scheme
        normalized.path = path
        guard let url = normalized.url else {
            throw EndpointError.invalid("服务地址格式不正确")
        }
        return url
    }

    static func todo(_ base: URL) -> URL {
        base.appending(path: "todo")
    }

    static func relay(_ base: URL) -> URL {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.scheme = "wss"
        components?.path = base.path + "/relay/ws"
        return components?.url ?? base
    }
}

/// One-time migration from the two-service layout. Runs after Face ID unlock
/// (the Keychain items are `WhenUnlockedThisDeviceOnly`) and is idempotent.
enum LegacyMigration {
    static let schemaKey = "bnote.schemaVersion"
    static let schemaVersion = 2

    static func runIfNeeded() {
        let defaults = UserDefaults.standard
        if defaults.integer(forKey: schemaKey) >= schemaVersion { return }

        if let legacy = KeychainStore.string(account: "todo-server") {
            if let base = baseFromLegacy(legacy) {
                UserDefaults.standard.set(base, forKey: ServerEndpoints.defaultsKey)
            }
        }
        for account in [
            "todo-server",
            "device-x25519-secret",
            "device-x25519-public",
            "mac-ed25519-public",
            "mac-x25519-public",
            "relay-room",
            "relay-url",
            "host-name",
        ] {
            KeychainStore.delete(account: account)
        }
        defaults.set(schemaVersion, forKey: schemaKey)
    }

    /// Maps a stored v1 endpoint to a base URL. The retired IP host has no
    /// successor, so it becomes the default; any other host keeps its origin
    /// after the known service suffix is removed.
    static func baseFromLegacy(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.contains("101.96.243.197") {
            return ServerEndpoints.defaultBase
        }
        for suffix in ["/todo", "/b-todo"] where text.hasSuffix(suffix) {
            text.removeLast(suffix.count)
        }
        guard let url = try? ServerEndpoints.normalize(text) else { return nil }
        return url.absoluteString
    }
}
