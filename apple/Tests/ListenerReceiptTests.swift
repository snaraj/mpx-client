import CryptoKit
import Foundation
import Security

/// Keep throwaway signing keys in memory. Only the mailbox test writes
/// synthetic data, in its own temporary directory.
enum ListenerReceiptTests {
    private static let name = "listen.example.invalid"
    private static let challenge = String(repeating: "a", count: 32)

    static func run() throws {
        try checkMailbox()
        let now = Date()
        let epoch = UInt64(now.timeIntervalSince1970)
        let approval = P256.Signing.PrivateKey(), ca = P256.Signing.PrivateKey()
        let client = P256.Signing.PrivateKey(), server = P256.Signing.PrivateKey()
        let root = try certificate(.root, key: ca, issuer: ca, now: now)
        let device = try certificate(.client, key: client, issuer: ca, now: now)
        let leaf = try certificate(.server, key: server, issuer: ca, now: now)
        let pin = SHA256.hash(data: leaf).map { String(format: "%02x", $0) }.joined()
        typealias Fields = [String: Any]
        let fields: Fields = [
            "version": 1, "profile": "listen", "challenge": challenge, "generation": String(repeating: "b", count: 32),
            "server": "0000000000000010", "host": name, "port": 12345, "session": 2, "library": "demo",
            "root": root.base64EncodedString(), "client": device.base64EncodedString(), "pin": pin,
            "issued": epoch, "expires": epoch + 300
        ]
        func encoded(_ object: Fields) throws -> Data {
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        }
        func receipt(_ data: Data, signature: Data? = nil, signer: P256.Signing.PrivateKey? = nil,
                     key: P256.Signing.PrivateKey? = nil,
                     expected: String = name, nonce: String = challenge, time: Date? = nil) throws -> ListenerReceipt {
            try ListenerReceipt(data, signature: signature ?? approval.signature(for: data).derRepresentation,
                                approval: (signer ?? approval).publicKey.x963Representation,
                                device: (key ?? client).publicKey.x963Representation,
                                challenge: nonce, host: expected, now: time ?? now)
        }
        func rejected(_ at: UInt = #line, _ build: () throws -> ListenerReceipt) throws {
            do { _ = try build(); preconditionFailure("Receipt accepted at line \(at)") }
            catch ListenerReceipt.Rejection.invalid { }
        }
        func trust(_ bytes: Data, intermediate: Data? = nil) throws -> SecTrust {
            var path = [SecCertificateCreateWithData(nil, bytes as CFData)!]
            if let intermediate { path.append(SecCertificateCreateWithData(nil, intermediate as CFData)!) }
            var trust: SecTrust?
            guard SecTrustCreateWithCertificates(path as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
                  let trust else { throw ListenerReceipt.Rejection.invalid }
            return trust
        }
        let data = try encoded(fields)
        let checked = try receipt(data)
        precondition(checked.server == 16 && checked.session == 2 && checked.port == 12345 && checked.host == name)
        precondition(checked.library == "demo" && checked.client == device && checked.issued == epoch &&
                     checked.expires == epoch + 300 && checked.generation == String(repeating: "b", count: 32))
        let peer = try trust(leaf)
        precondition(checked.accepts(peer))
        let other = try trust(certificate(.server, key: P256.Signing.PrivateKey(), issuer: ca, now: now))
        precondition(!checked.accepts(other))
        // Sign the matching leaf digest in each negative control. Pin
        // mismatch alone must not be enough to make these tests pass.
        func rejectPinned(_ bytes: Data, intermediate: Data? = nil) throws {
            var changed = fields
            changed["pin"] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let authorization = try receipt(encoded(changed))
            let peer = try trust(bytes, intermediate: intermediate)
            precondition(!authorization.accepts(peer))
        }
        try rejectPinned(certificate(.server, key: server, issuer: P256.Signing.PrivateKey(), now: now))
        try rejectPinned(certificate(.server, key: client, issuer: ca, now: now))
        try rejectPinned(certificate(.server, key: server, issuer: ca, now: now.addingTimeInterval(-7200)))
        let issuer = P256.Signing.PrivateKey()
        let intermediate = try certificate(.intermediate, key: issuer, issuer: ca, now: now)
        try rejectPinned(certificate(.server, key: server, issuer: issuer, now: now, parent: .intermediate),
                         intermediate: intermediate)
        var mismatch = fields
        mismatch["host"] = "elsewhere.example.invalid"
        let wrongName = try receipt(encoded(mismatch), expected: "elsewhere.example.invalid")
        precondition(!wrongName.accepts(peer))
        mismatch = fields
        mismatch["pin"] = String(repeating: "0", count: 64)
        let wrongPin = try receipt(encoded(mismatch))
        precondition(!wrongPin.accepts(peer))
        // A previous evaluation on the same trust cannot be reused.
        precondition(checked.accepts(peer))

        try rejected { try receipt(data, signer: P256.Signing.PrivateKey()) }
        try rejected { try receipt(data, key: server) }
        try rejected { try receipt(data, nonce: String(repeating: "f", count: 32)) }
        try rejected { try receipt(data, expected: "elsewhere.example.invalid") }
        try rejected { try receipt(data, time: Date(timeIntervalSince1970: Double(epoch - 1))) }
        try rejected { try receipt(data, time: Date(timeIntervalSince1970: Double(epoch + 300))) }
        try rejected { try receipt(data, signature: approval.signature(for: data).derRepresentation + Data([0])) }
        try rejected { try receipt(data, signature: approval.signature(for: Data()).derRepresentation) }
        try rejected { try receipt(data + Data([10])) }
        try rejected { try receipt(Data(repeating: 32, count: 51_201)) }
        let json = String(decoding: data, as: UTF8.self)
        for value in [json.replacingOccurrences(of: #""version":1"#, with: #""version":1.0"#),
                      json.replacingOccurrences(of: #""version":1"#, with: #""version":1,"version":1"#),
                      json.replacingOccurrences(of: #""session":2"#, with: #""session":2e0"#),
                      json.replacingOccurrences(of: #""listen""#, with: #""li\u0073ten""#)] {
            try rejected { try receipt(Data(value.utf8)) }
        }
        for key in fields.keys {
            var changed = fields
            changed[key] = nil
            try rejected { try receipt(encoded(changed)) }
        }
        let altered: [(String, Any)] = [
            ("profile", "trial"), ("version", 2), ("profile", "LISTEN"), ("control", true),
            ("issued", epoch + 1), ("expires", epoch + 301), ("expires", epoch), ("issued", epoch + 301),
            ("generation", String(repeating: "A", count: 32)), ("generation", "a"),
            ("session", 0), ("session", 9), ("port", 1023), ("port", 65536),
            ("server", "0000000000000000"), ("server", "10"), ("server", "000000000000000A"),
            ("library", ""), ("library", "two words"), ("library", String(repeating: "x", count: 65)),
            ("pin", "a"), ("pin", String(repeating: "A", count: 64)),
            ("root", root.base64EncodedString() + "="), ("client", (device + root).base64EncodedString()),
            ("root", try certificate(.root, key: P256.Signing.PrivateKey(), issuer: ca, now: now).base64EncodedString()),
            ("client", leaf.base64EncodedString()),
            ("client", try certificate(.client, key: client, issuer: P256.Signing.PrivateKey(), now: now).base64EncodedString()),
            ("client", try certificate(.client, key: client, issuer: ca, now: now.addingTimeInterval(-7200)).base64EncodedString())
        ]
        for (field, value) in altered {
            var changed = fields
            changed[field] = value
            try rejected { try receipt(encoded(changed)) }
        }
        for host in ["", "example", "127.0.0.1", "a..invalid", "-bad.invalid", "bad-.invalid",
                     "Listen.example.invalid", "listen.example.invalid.", "a_1.invalid", "a.invalid:443",
                     "a.invalid/hello", String(repeating: "a", count: 64) + ".invalid"] {
            var changed = fields
            changed["host"] = host
            try rejected { try receipt(encoded(changed), expected: host) }
        }
        print("PASS canonical signed listening receipt, device binding, direct TLS chain, host, pin and expiry")
    }

    @MainActor static func arrivals() async throws {
        let worker = ListenerWorker()
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: base) }
        let folder = base.appendingPathComponent("MPX Listening", isDirectory: true)
        let box = try ListeningMailbox(base: base, challenge: challenge, point: Data([4]) + Data(count: 64))
        for suffixes in [[".json", ".der"], [".der", ".json"]] {
            try box.publish()
            let arrival = ListeningArrival()
            var results = 0
            func poll() -> Task<Void, Never>? {
                arrival.poll(on: worker, read: { try box.read() }) { reply in
                    precondition(reply?.0 == Data([1]) && reply?.1 == Data([2]))
                    results += 1
                }
            }
            for suffix in suffixes {
                let pending = poll()!
                for _ in 0..<1_000 { precondition(poll() == nil) }
                await pending.value
                precondition(results == 0)
                let url = folder.appendingPathComponent(challenge + suffix)
                try Data([suffix == ".json" ? 1 : 2]).write(to: url, options: [.atomic, .completeFileProtection])
                try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
            await poll()!.value
            precondition(results == 1 && poll() == nil)
            try box.clear()
        }
        // Disappearing requests are terminal, unlike a pending reply.
        let removed = ListeningArrival()
        var failed = false
        await removed.poll(on: worker, read: { try box.read() }) { failed = $0 == nil }!.value
        precondition(failed && removed.poll(on: worker, read: { 1 }, finish: { _ in }) == nil)

        // Cancel while the worker is paused, then let a valid result arrive.
        let late = ListeningArrival()
        let release = DispatchSemaphore(value: 0)
        var delivered = false
        var pending: Task<Void, Never>?
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            pending = late.poll(on: worker, read: {
                started.resume()
                guard release.wait(timeout: .now() + 5) == .success else { throw LocalError.file }
                return 1
            }) { _ in delivered = true }
        }
        late.cancel()
        release.signal()
        await pending!.value
        precondition(!delivered && late.poll(on: worker, read: { 1 }, finish: { _ in }) == nil)
        print("PASS both approval orders, overlapping ticks, missing request and cancellation during read")
    }

    private static func checkMailbox() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: base, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: base) }
        let folder = base.appendingPathComponent("MPX Listening", isDirectory: true)
        func leaf(_ name: String) -> URL { folder.appendingPathComponent(name) }
        func write(_ url: URL, _ bytes: Data) throws {
            try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        func invalid(_ line: UInt = #line, _ operation: () throws -> Void) throws {
            do { try operation(); preconditionFailure("Invalid mailbox accepted at line \(line)") }
            catch LocalError.file { }
        }
        func waiting(_ box: ListeningMailbox) throws {
            do { _ = try box.read(); preconditionFailure("Missing approval accepted") }
            catch ListeningMailbox.Pending.missing { }
        }

        // Exercise canonical base64 including slashes and padding. This is
        // an inert byte pattern, independent of certificate verification.
        let point = Data([4]) + Data(repeating: 255, count: 64)
        for name in [String(challenge.dropLast()), challenge.uppercased(), "/" + String(challenge.dropFirst())] {
            try invalid { _ = try ListeningMailbox(base: base, challenge: name, point: point) }
        }
        for malformed in [Data(point.dropLast()), Data(count: 65)] {
            try invalid { _ = try ListeningMailbox(base: base, challenge: challenge, point: malformed) }
        }
        let box = try ListeningMailbox(base: base, challenge: challenge, point: point)
        let request = leaf("request.json")
        let receipt = leaf(challenge + ".json")
        let signature = leaf(challenge + ".der")
        try box.publish()
        let published = try Data(contentsOf: request)
        let expected = #"{"challenge":"\#(challenge)","point":"\#(point.base64EncodedString())"}"#
        precondition(published == Data(expected.utf8))
        let mode = try files.attributesOfItem(atPath: request.path)[.posixPermissions] as? NSNumber
        precondition(mode?.intValue == 0o600)
        try waiting(box)
        let unrelated = leaf("receipt.json")
        try write(unrelated, Data([17]))
        try write(leaf("approval.der"), Data([18]))
        try waiting(box)
        let body = Data(repeating: 19, count: 51_200)
        let proof = Data(repeating: 20, count: 72)
        try write(receipt, body)
        try waiting(box)
        try write(signature, proof)
        let pair = try box.read()
        precondition(pair.0 == body && pair.1 == proof)
        for (url, valid) in [(receipt, body), (signature, proof)] {
            for bad in [Data(), valid + Data([0])] {
                try write(url, bad)
                try invalid { _ = try box.read() }
            }
            try write(url, valid)
        }
        for (url, mode) in [(folder, 0o700), (receipt, 0o600), (signature, 0o600), (request, 0o600)] {
            try files.setAttributes([.posixPermissions: mode | 0o040], ofItemAtPath: url.path)
            try invalid { _ = try box.read() }
            try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        }
        try files.removeItem(at: receipt)
        try files.createSymbolicLink(at: receipt, withDestinationURL: unrelated)
        try invalid { _ = try box.read() }
        try invalid { try box.clear() }
        try files.removeItem(at: receipt)
        try files.linkItem(at: unrelated, to: receipt)
        try invalid { _ = try box.read() }
        try invalid { try box.clear() }
        try files.removeItem(at: receipt)
        try write(receipt, body)

        // The previous pair is complete when a new request replaces it.
        // A delayed read or close must never consume the new request.
        let next = String(repeating: "b", count: 32)
        let replacement = try ListeningMailbox(base: base, challenge: next, point: point)
        try replacement.publish()
        try invalid { _ = try box.read() }
        try waiting(replacement)
        try write(leaf(next + ".json"), Data([21]))
        try write(leaf(next + ".der"), Data([22]))
        try box.clear()
        try box.clear()
        precondition(!files.fileExists(atPath: receipt.path) && !files.fileExists(atPath: signature.path))
        let fresh = try replacement.read()
        precondition(fresh.0 == Data([21]) && fresh.1 == Data([22]))
        try replacement.clear()
        let remaining = try files.contentsOfDirectory(atPath: folder.path)
        precondition(Set(remaining) == ["receipt.json", "approval.der"])
        let preserved = try Data(contentsOf: unrelated)
        precondition(preserved == Data([17]))
        print("PASS listening mailbox publication, pending approval, file bounds and isolated replacement cleanup")
    }

    // A minimal test-only certificate writer. Security framework evaluates
    // the resulting X.509 certificates with network fetch disabled.
    private enum Role: UInt8 { case root = 1, client, server, intermediate }

    private static func der(_ tag: UInt8, _ bytes: Data) -> Data {
        let count = bytes.count
        precondition(count < 65_536)
        var header = Data([tag])
        if count < 128 { header.append(UInt8(count)) }
        else if count < 256 { header += Data([0x81, UInt8(count)]) }
        else { header += Data([0x82, UInt8(count >> 8), UInt8(count & 255)]) }
        return header + bytes
    }

    private static func seq(_ data: Data) -> Data { der(0x30, data) }

    private static func certificate(_ role: Role, key: P256.Signing.PrivateKey, issuer: P256.Signing.PrivateKey, now: Date,
                                    parent: Role = .root) throws -> Data {
        func subject(_ role: Role) -> Data {
            let value = role == .server ? name : "Synthetic \(role)"
            return seq(der(0x31, seq(Data([6, 3, 85, 4, 3]) + der(12, Data(value.utf8)))))
        }
        func identifier(_ key: P256.Signing.PrivateKey) -> Data {
            Data(SHA256.hash(data: key.publicKey.x963Representation).prefix(20))
        }
        func ext(_ id: UInt8, _ payload: Data, critical: Bool = false) -> Data {
            let flag = critical ? Data([1, 1, 255]) : Data()
            return seq(Data([6, 3, 85, 29, id]) + flag + der(4, payload))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyMMddHHmmss'Z'"
        func time(_ offset: Double) -> Data {
            der(23, Data(formatter.string(from: now.addingTimeInterval(offset)).utf8))
        }
        let algorithm = seq(Data([6, 8, 42, 134, 72, 206, 61, 4, 3, 2]))
        let curve = seq(Data([6, 7, 42, 134, 72, 206, 61, 2, 1, 6, 8, 42, 134, 72, 206, 61, 3, 1, 7]))
        let publicKey = seq(curve + der(3, Data([0]) + key.publicKey.x963Representation))
        var extensions = ext(14, der(4, identifier(key)))
        extensions += ext(35, seq(der(0x80, identifier(issuer))))
        if role == .root || role == .intermediate {
            extensions += ext(19, seq(Data([1, 1, 255])), critical: true)
            extensions += ext(15, der(3, Data([1, 6])), critical: true)
        } else {
            extensions += ext(19, seq(Data()), critical: true)
            extensions += ext(15, der(3, Data([7, 128])), critical: true)
            extensions += ext(37, seq(Data([6, 8, 43, 6, 1, 5, 5, 7, 3, role == .server ? 1 : 2])))
            if role == .server { extensions += ext(17, seq(der(0x82, Data(name.utf8)))) }
        }
        var fields = Data([0xa0, 3, 2, 1, 2, 2, 1, role.rawValue])
        fields += algorithm + subject(parent) + seq(time(-1800) + time(3600))
        fields += subject(role) + publicKey + der(0xa3, seq(extensions))
        let tbs = seq(fields)
        let signature = try issuer.signature(for: tbs).derRepresentation
        return seq(tbs + algorithm + der(3, Data([0]) + signature))
    }
}
