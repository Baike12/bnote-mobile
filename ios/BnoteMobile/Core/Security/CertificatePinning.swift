import CryptoKit
import Foundation
import Security

/// Pins the VPS leaf certificate by SPKI.
///
/// The delegate is the only place TLS is decided. The server certificate is
/// self-signed, so it has no system trust anchor until the profile is
/// installed; the app must therefore be the verifier: identity comes from the
/// pinned SPKI (the exact key), and the certificate's own validity window is
/// checked here. ATS stays on and nothing globally disables evaluation.
///
/// SPKI (not the whole certificate) is pinned so a renewal that keeps the key
/// would still work; the current certificate is self-signed, so it is also its
/// own root.
final class PinnedTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              Self.matchesPin(leaf),
              Self.isWithinValidity(leaf)
        else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    static func matchesPin(_ certificate: SecCertificate) -> Bool {
        let data = SecCertificateCopyData(certificate) as Data
        guard let spki = DER.subjectPublicKeyInfo(from: data) else { return false }
        let digest = Data(SHA256.hash(data: spki)).base64EncodedString()
        return digest == PinnedCert.spkiSHA256Base64
    }

    /// The X.509 `notBefore ≤ now ≤ notAfter` window, read from the DER
    /// `Validity` sequence. (iOS has no `SecCertificateCopyValues`.) A
    /// certificate whose window cannot be read is refused rather than given
    /// the benefit of the doubt.
    static func isWithinValidity(_ certificate: SecCertificate, now: Date = Date()) -> Bool {
        let data = SecCertificateCopyData(certificate) as Data
        guard let window = DER.validity(from: data) else { return false }
        return window.notBefore <= now && now <= window.notAfter
    }
}

/// The minimum DER navigation needed to cut SubjectPublicKeyInfo out of an
/// X.509 certificate: `Certificate → tbsCertificate → … → SPKI`.
enum DER {
    struct TLV {
        let tag: UInt8
        let content: ArraySlice<UInt8>
        let raw: ArraySlice<UInt8>
    }

    struct Reader {
        let bytes: [UInt8]
        var offset = 0

        init(_ data: Data) {
            bytes = [UInt8](data)
        }

        mutating func next() -> TLV? {
            guard offset < bytes.count else { return nil }
            let start = offset
            let tag = bytes[offset]
            offset += 1
            guard offset < bytes.count else { return nil }
            var length = Int(bytes[offset])
            offset += 1
            if length & 0x80 != 0 {
                let count = length & 0x7f
                guard count > 0, count <= 4, offset + count <= bytes.count else { return nil }
                length = 0
                for _ in 0..<count {
                    length = (length << 8) | Int(bytes[offset])
                    offset += 1
                }
            }
            guard length >= 0, offset + length <= bytes.count else { return nil }
            let contentStart = offset
            offset += length
            return TLV(
                tag: tag,
                content: bytes[contentStart..<offset],
                raw: bytes[start..<offset]
            )
        }

        mutating func skip(_ count: Int) -> Bool {
            for _ in 0..<count where next() == nil { return false }
            return true
        }
    }

    /// The certificate's `Validity` sequence: `validity` is the fifth field of
    /// `tbsCertificate` after the optional version, serial, signature and
    /// issuer. Times are UTCTime (`YYMMDDHHMMSSZ`, 1950–2049) or
    /// GeneralizedTime (`YYYYMMDDHHMMSSZ`).
    static func validity(from certificate: Data) -> (notBefore: Date, notAfter: Date)? {
        var outer = Reader(certificate)
        guard let cert = outer.next(), cert.tag == 0x30 else { return nil }
        var body = Reader(Data(cert.content))
        guard let tbs = body.next(), tbs.tag == 0x30 else { return nil }
        var tbsBody = Reader(Data(tbs.content))
        if let first = peekTag(tbsBody), first == 0xa0 {
            _ = tbsBody.next()
        }
        guard tbsBody.skip(3) else { return nil } // serial, signature, issuer
        guard let window = tbsBody.next(), window.tag == 0x30 else { return nil }
        var times = Reader(Data(window.content))
        guard let notBeforeTLV = times.next(),
              let notAfterTLV = times.next(),
              let notBefore = parseTime(notBeforeTLV),
              let notAfter = parseTime(notAfterTLV)
        else { return nil }
        return (notBefore, notAfter)
    }

    private static func parseTime(_ tlv: TLV) -> Date? {
        guard tlv.tag == 0x17 || tlv.tag == 0x18,
              let text = String(bytes: tlv.content, encoding: .ascii),
              text.hasSuffix("Z")
        else { return nil }
        let digits = Array(text.dropLast())
        func number(_ start: Int, _ length: Int) -> Int? {
            guard start + length <= digits.count else { return nil }
            return Int(String(digits[start..<(start + length)]))
        }
        var components = DateComponents()
        components.timeZone = TimeZone(identifier: "UTC")
        var offset = 0
        if tlv.tag == 0x18 {
            guard let year = number(0, 4) else { return nil }
            components.year = year
            offset = 4
        } else {
            guard let year = number(0, 2) else { return nil }
            // RFC 5280: UTCTime years 50–99 are 19xx, 00–49 are 20xx.
            components.year = year < 50 ? 2000 + year : 1900 + year
            offset = 2
        }
        guard let month = number(offset, 2),
              let day = number(offset + 2, 2),
              let hour = number(offset + 4, 2),
              let minute = number(offset + 6, 2),
              let second = number(offset + 8, 2)
        else { return nil }
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return Calendar(identifier: .gregorian).date(from: components)
    }

    static func subjectPublicKeyInfo(from certificate: Data) -> Data? {
        var outer = Reader(certificate)
        guard let cert = outer.next(), cert.tag == 0x30 else { return nil }
        var body = Reader(Data(cert.content))
        guard let tbs = body.next(), tbs.tag == 0x30 else { return nil }
        var tbsBody = Reader(Data(tbs.content))

        // [0] version (optional), serial, signature, issuer, validity, subject.
        if let first = peekTag(tbsBody), first == 0xa0 {
            _ = tbsBody.next()
        }
        guard tbsBody.skip(4) else { return nil } // serial, sig alg, issuer, validity
        guard tbsBody.skip(1) else { return nil } // subject
        guard let spki = tbsBody.next(), spki.tag == 0x30 else { return nil }
        return Data(spki.raw)
    }

    private static func peekTag(_ reader: Reader) -> UInt8? {
        guard reader.offset < reader.bytes.count else { return nil }
        return reader.bytes[reader.offset]
    }
}
