import CryptoKit
import Foundation
import Security

/// A signed description of one pre-authorized listening grant. None of the
/// verification key, device point, challenge or expected name comes from
/// the message. The caller owns single use and monotonic expiry through
/// playback. Run Security evaluations on a worker before admitting bytes.
struct ListenerReceipt: Sendable {
    enum Rejection: Error { case invalid }

    let server: UInt64
    let library: String
    let session: UInt8
    let host: String
    let port: UInt16
    let issued, expires: UInt64
    let client: Data
    let generation: String

    private let root: Data
    private let pin: String
    private let otherKeys: Set<Data>

    private struct Wire: Codable {
        let challenge, client, generation, host, library, pin, profile, root, server: String
        let issued, expires: UInt64
        let port: UInt16
        let session, version: UInt8
    }

    init(_ data: Data, signature: Data, approval: Data, device: Data,
         challenge: String, host: String, now: Date = Date()) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard (1...51_200).contains(data.count), (8...72).contains(signature.count),
              let signer = Self.key(approval), Self.key(device) != nil, approval != device,
              let proof = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              proof.derRepresentation == signature, signer.isValidSignature(proof, for: data),
              data.allSatisfy({ (32...126).contains($0) }), ListenerProbe.fieldCount(data) == 14,
              let wire = try? JSONDecoder().decode(Wire.self, from: data),
              (try? encoder.encode(wire)) == data,
              wire.version == 1, wire.profile == "listen",
              Self.hex(wire.challenge, 32), wire.challenge.utf8.elementsEqual(challenge.utf8),
              Self.hex(wire.generation, 32), Self.hex(wire.pin, 64),
              Self.hex(wire.server, 16), let server = UInt64(wire.server, radix: 16), server != 0,
              Self.dns(wire.host), wire.host.utf8.elementsEqual(host.utf8), wire.port >= 1024,
              ListenerProbe(library: wire.library, session: wire.session, profile: .listening).state != .rejected,
              wire.issued < wire.expires, wire.expires - wire.issued <= 300,
              Self.valid(now, wire.issued, wire.expires),
              let root = Self.base64(wire.root), let client = Self.base64(wire.client),
              let ca = Self.certificate(root), let leaf = Self.certificate(client),
              let anchorKey = Self.point(ca), anchorKey != approval, anchorKey != device,
              Self.point(leaf) == device,
              Self.direct(leaf, ca, policy: SecPolicyCreateSSL(false, nil), now: now) else {
            throw Rejection.invalid
        }
        self.server = server
        self.library = wire.library
        self.session = wire.session
        self.host = wire.host
        self.port = wire.port
        self.issued = wire.issued
        self.expires = wire.expires
        self.client = client
        self.generation = wire.generation
        self.root = root
        self.pin = wire.pin
        self.otherKeys = [approval, device, anchorKey]
    }

    /// Rebuild trust from the pinned leaf and direct anchor as well as
    /// checking the TLS chain. A prior trust decision on the supplied
    /// object cannot substitute for the independent SSL evaluation.
    func accepts(_ trust: SecTrust) -> Bool {
        verifiesServer(trust, at: Date()) && Self.valid(Date(), issued, expires)
    }

    // A deterministic policy check is useful for synthetic cross-language
    // vectors. A real handshake always rechecks the current time above.
    func verifiesServer(_ trust: SecTrust, at now: Date) -> Bool {
        let policy = SecPolicyCreateSSL(true, host as CFString)
        guard Self.valid(now, issued, expires), let ca = Self.certificate(root),
              let leaf = Self.evaluate(trust, ca, policy, now),
              let point = Self.point(leaf), !otherKeys.contains(point) else { return false }
        let hash = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
        return hash.map { String(format: "%02x", $0) }.joined() == pin &&
            Self.direct(leaf, ca, policy: policy, now: now)
    }

    private static func valid(_ now: Date, _ issued: UInt64, _ expires: UInt64) -> Bool {
        let time = now.timeIntervalSince1970
        return time.isFinite && Double(issued) <= time && time < Double(expires)
    }

    private static func hex(_ value: String, _ length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func dns(_ value: String) -> Bool {
        guard (1...253).contains(value.utf8.count) else { return false }
        let labels = value.utf8.split(separator: 46, omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.last?.contains(where: { (97...122).contains($0) }) == true &&
            labels.allSatisfy { label in
                (1...63).contains(label.count) && label.first != 45 && label.last != 45 &&
                    label.allSatisfy { $0 == 45 || (48...57).contains($0) || (97...122).contains($0) }
            }
    }

    private static func base64(_ string: String) -> Data? {
        guard let data = Data(base64Encoded: string), data.base64EncodedString() == string else { return nil }
        return data
    }

    private static func key(_ point: Data) -> P256.Signing.PublicKey? {
        guard point.count == 65, point.first == 4 else { return nil }
        return try? P256.Signing.PublicKey(x963Representation: point)
    }

    private static func point(_ certificate: SecCertificate) -> Data? {
        guard let publicKey = SecCertificateCopyKey(certificate),
              let bytes = SecKeyCopyExternalRepresentation(publicKey, nil),
              key(bytes as Data) != nil else { return nil }
        return bytes as Data
    }

    private static func certificate(_ bytes: Data) -> SecCertificate? {
        // Require exactly one DER sequence. In particular do not let a
        // platform parser silently ignore an appended second certificate.
        let prefix = Array(bytes.prefix(4))
        guard prefix.count == 4, prefix[0] == 0x30 else { return nil }
        switch prefix[1] {
        case 0...127: guard bytes.count == 2 + Int(prefix[1]) else { return nil }
        case 0x81: guard prefix[2] >= 128, bytes.count == 3 + Int(prefix[2]) else { return nil }
        case 0x82: guard prefix[2] != 0, bytes.count == 4 + 256 * Int(prefix[2]) + Int(prefix[3]) else { return nil }
        default: return nil
        }
        guard let result = SecCertificateCreateWithData(nil, bytes as CFData),
              SecCertificateCopyData(result) as Data == bytes else { return nil }
        return result
    }

    private static func direct(_ leaf: SecCertificate, _ root: SecCertificate,
                               policy: SecPolicy, now: Date) -> Bool {
        var fresh: SecTrust?
        guard SecTrustCreateWithCertificates([leaf, root] as CFArray, policy, &fresh) == errSecSuccess,
              let fresh, let checked = evaluate(fresh, root, policy, now) else { return false }
        return SecCertificateCopyData(checked) as Data == SecCertificateCopyData(leaf) as Data
    }

    private static func evaluate(_ trust: SecTrust, _ root: SecCertificate, _ policy: SecPolicy,
                                 _ now: Date) -> SecCertificate? {
        guard SecTrustSetPolicies(trust, policy) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [root] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetVerifyDate(trust, now as CFDate) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let path = SecTrustCopyCertificateChain(trust) as? [SecCertificate], path.count == 2,
              SecCertificateCopyData(path[1]) as Data == SecCertificateCopyData(root) as Data else { return nil }
        return path[0]
    }
}
