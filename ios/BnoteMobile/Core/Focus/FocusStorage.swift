import Foundation

/// Everything the focus tab keeps between launches. Separate from the
/// Keychain because none of it is secret: a session, the plan and the
/// finished-session history.
struct FocusState: Codable, Sendable {
    var session: FocusSession?
    var plan: FocusPlan
    var history: [FocusSession]
    /// The scheduled block (`YYYY-MM-DD-HH`) the user left through the reason
    /// sheet. The app never auto-starts that hour again.
    var exitedBlock: String?

    init(
        session: FocusSession? = nil,
        plan: FocusPlan = FocusPlan(),
        history: [FocusSession] = [],
        exitedBlock: String? = nil
    ) {
        self.session = session
        self.plan = plan
        self.history = history
        self.exitedBlock = exitedBlock
    }
}

/// One JSON file under Application Support. Writes are atomic, and a file
/// that cannot be read is treated as "no state" instead of failing the app.
struct FocusStorage: Sendable {
    let directory: URL

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directory = base.appendingPathComponent("bnote", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    var stateURL: URL {
        directory.appendingPathComponent("focus-state.json")
    }

    func load() -> FocusState {
        guard let data = try? Data(contentsOf: stateURL) else { return FocusState() }
        let decoder = JSONDecoder()
        guard let state = try? decoder.decode(FocusState.self, from: data) else { return FocusState() }
        return state
    }

    func save(_ state: FocusState) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }
}
