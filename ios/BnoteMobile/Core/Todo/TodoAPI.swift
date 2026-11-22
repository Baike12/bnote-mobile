import Foundation

/// REST + SSE client for the b-todo server.
///
/// Auth is the derived Bearer token, never the raw key (`TodoCrypto`). The SSE
/// stream is a `GET` with an Authorization header because `EventSource` cannot
/// set one; `Last-Event-ID` replays the missed window after a drop.
struct TodoAPI: Sendable {
    struct DaySummary: Codable, Sendable {
        let date: String
        let rev: Int
        let updatedBy: String?
        let updatedAt: Int64?
    }

    struct DayDoc: Codable, Sendable {
        let date: String
        let rev: Int
        let n: String
        let c: String
        let updatedBy: String?
        let updatedAt: Int64?
    }

    struct PutBody: Codable, Sendable {
        let baseRev: Int
        let force: Bool?
        let n: String
        let c: String
        let deviceId: String
        let deviceName: String
    }

    struct PutResponse: Codable, Sendable {
        let rev: Int?
        let n: String?
        let c: String?
        let updatedBy: String?
    }

    enum APIError: Error, LocalizedError, Sendable {
        case status(Int, String)
        case network(String)

        var errorDescription: String? {
            switch self {
            case .status(401, _): return "密钥已失效或服务器拒绝访问"
            case .status(let code, let path): return "服务器返回 \(code)（\(path)）"
            case .network(let detail): return "无法连接待办服务器：\(detail)"
            }
        }
    }

    enum PutOutcome: Sendable {
        case ok(rev: Int)
        case conflict(rev: Int, n: String?, c: String?, updatedBy: String?)
        case unauthorized
        case failed(Int)
    }

    let base: URL
    let token: String
    private let session: URLSession

    init(base: URL, token: String) {
        self.base = base
        self.token = token
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 120
        self.session = URLSession(
            configuration: configuration,
            delegate: PinnedTrustDelegate(),
            delegateQueue: nil
        )
    }

    func ping() async throws -> Bool {
        let (status, _) = try await request(method: "GET", path: "api/ping")
        return status == 200
    }

    func listDays() async throws -> [DaySummary] {
        let (status, data) = try await request(method: "GET", path: "api/days")
        guard status == 200 else { throw APIError.status(status, "api/days") }
        return try JSONDecoder().decode([DaySummary].self, from: data)
    }

    func getDay(_ date: String) async throws -> DayDoc? {
        let (status, data) = try await request(method: "GET", path: "api/days/\(date)")
        if status == 404 { return nil }
        guard status == 200 else { throw APIError.status(status, "api/days/\(date)") }
        return try JSONDecoder().decode(DayDoc.self, from: data)
    }

    func putDay(_ date: String, body: PutBody) async throws -> PutOutcome {
        let encoded = try JSONEncoder().encode(body)
        let (status, data) = try await request(
            method: "PUT",
            path: "api/days/\(date)",
            body: encoded
        )
        switch status {
        case 200:
            let decoded = try? JSONDecoder().decode(PutResponse.self, from: data)
            return .ok(rev: decoded?.rev ?? body.baseRev)
        case 409:
            let decoded = try? JSONDecoder().decode(PutResponse.self, from: data)
            return .conflict(
                rev: decoded?.rev ?? 0,
                n: decoded?.n,
                c: decoded?.c,
                updatedBy: decoded?.updatedBy
            )
        case 401:
            return .unauthorized
        default:
            return .failed(status)
        }
    }

    /// The raw SSE byte stream; the caller parses frames so it can resume with
    /// the last seen `id`.
    func eventStream(lastSeq: Int?) async throws -> URLSession.AsyncBytes {
        var request = URLRequest(url: url(path: "api/events"))
        request.httpMethod = "GET"
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let lastSeq {
            request.setValue(String(lastSeq), forHTTPHeaderField: "Last-Event-ID")
        }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIError.network("no response")
        }
        guard http.statusCode == 200 else {
            throw APIError.status(http.statusCode, "api/events")
        }
        return bytes
    }

    // MARK: - Internals

    private func url(path: String) -> URL {
        base.appending(path: path)
    }

    private func request(method: String, path: String, body: Data? = nil) async throws -> (Int, Data) {
        var request = URLRequest(url: url(path: path))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = body
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw APIError.network("no response")
            }
            return (http.statusCode, data)
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.network(error.localizedDescription)
        }
    }
}

/// One SSE frame, parsed as `id:` / `data:` lines terminated by a blank line.
struct TodoSyncEvent: Codable, Sendable {
    let seq: Int
    let kind: String
    let date: String
    let rev: Int
    let device: String
    let n: String
    let c: String
}

/// Incremental SSE parser. Comment lines (`: ping`) are heartbeats and produce
/// no frame; malformed data must not kill the stream.
struct SSEParser {
    private var id: Int?
    private var data: [String] = []

    mutating func consume(line: String) -> TodoSyncEvent? {
        if line.isEmpty {
            defer {
                id = nil
                data = []
            }
            guard let text = data.isEmpty ? nil : data.joined(separator: "\n"),
                  let bytes = text.data(using: .utf8)
            else { return nil }
            return try? JSONDecoder().decode(TodoSyncEvent.self, from: bytes)
        }
        if line.hasPrefix(":") { return nil }
        if let value = field(line, name: "id") {
            id = Int(value)
        } else if let value = field(line, name: "data") {
            data.append(value)
        }
        return nil
    }

    private func field(_ line: String, name: String) -> String? {
        let prefix = name + ":"
        guard line.hasPrefix(prefix) else { return nil }
        let value = line.dropFirst(prefix.count)
        return value.hasPrefix(" ") ? String(value.dropFirst()) : String(value)
    }
}
