import Foundation

/// One direction of the E2E channel: a ChaCha20-Poly1305 key, the next `seq`,
/// and the replay window for what arrives. Seq 1 carries `hs_confirm` /
/// `hs_ok`, so application traffic starts at 2 (`protocol/v2.md` §6.3) —
/// `beginApplication()` enforces that on both directions.
struct SecureChannel: Sendable {
    let h2t: Data
    let t2h: Data
    let room: String
    private(set) var outgoingSeq: UInt64 = 1
    private(set) var incomingSeq: UInt64 = 1
    private var replay = ReplayWindow()
    private(set) var established = false

    enum ChannelError: Error, CustomStringConvertible {
        case replay(UInt64)
        case notEstablished(UInt64)
        var description: String {
            switch self {
            case .replay(let seq): return "replayed or stale seq \(seq)"
            case .notEstablished(let seq): return "seq \(seq) before the handshake finished"
            }
        }
    }

    init(psk: Data, sharedSecret: Data, transcript: Data, room: String) {
        let keys = ProtocolCrypto.deriveKeys(
            psk: psk,
            sharedSecret: sharedSecret,
            transcript: transcript
        )
        self.h2t = keys.h2t
        self.t2h = keys.t2h
        self.room = room
    }

    /// Idempotent: the receive path may switch to application traffic as soon
    /// as it sees seq 2, before the handshake caller resumes.
    mutating func beginApplication() {
        guard !established else { return }
        established = true
        outgoingSeq = 2
        incomingSeq = 2
    }

    mutating func seal(_ plaintext: Data) throws -> (seq: UInt64, message: Data) {
        let seq = outgoingSeq
        outgoingSeq += 1
        let sealed = try ProtocolCrypto.seal(
            key: t2h,
            room: room,
            sender: "terminal",
            seq: seq,
            plaintext: plaintext
        )
        return (seq, sealed)
    }

    mutating func open(seq: UInt64, message: Data) throws -> Data {
        if established && seq < inboundFloor { throw ChannelError.notEstablished(seq) }
        // Decrypt before touching the window: a damaged frame must not consume
        // the sequence number and make a later valid frame look replayed.
        let plaintext = try ProtocolCrypto.open(
            key: h2t,
            room: room,
            sender: "host",
            seq: seq,
            message: message
        )
        guard replay.accept(seq) else { throw ChannelError.replay(seq) }
        return plaintext
    }

    private var inboundFloor: UInt64 { incomingSeq }
}
