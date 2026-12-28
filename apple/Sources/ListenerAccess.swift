import CryptoKit
import Foundation
import Observation
import Security
import os

// An approval is independent of the receipt it authenticates. Only a
// separately reviewed private phone build can contain the pinned host and
// public verification key. No settings, URL or downloaded file can opt in.
private struct ListeningPolicy: Decodable, Sendable {
    let host: String
    let approval: Data

    static func installed() -> Self? {
        #if MPX_PRIVATE_LISTENING && os(iOS) && !targetEnvironment(simulator)
        guard let url = Bundle.main.url(forResource: "MPXListening", withExtension: "plist"),
              let data = try? Data(contentsOf: url), data.count <= 4096,
              let policy = try? PropertyListDecoder().decode(Self.self, from: data),
              ListenerReceipt.dns(policy.host),
              (try? P256.Signing.PublicKey(x963Representation: policy.approval)) != nil
        else { return nil }
        return policy
        #else
        return nil
        #endif
    }
}

// One private qualification exchange. The secure key and clock anchor
// live only for this visit. A relaunch cannot resume a pending approval.
// The immutable SecKey reference crosses from creation to the UI owner
// exactly once. Only take() passes it to Security to form the identity.
// The approval worker uses public data and never operates on the key.
private struct ListeningVisit: @unchecked Sendable {
    let key: SecKey
    let point: Data
    let challenge: String
    let mailbox: ListeningMailbox
    let wall = Date()
    let start = ContinuousClock.now

    init() throws {
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                          .privateKeyUsage, nil) else { throw LocalError.file }
        let attributes: [CFString: Any] = [
            kSecAttrTokenID: kSecAttrTokenIDSecureEnclave,
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false, kSecAttrAccessControl: access] as [CFString: Any]
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let info = SecKeyCopyAttributes(key) as? [CFString: Any],
              info[kSecAttrTokenID] as? String == kSecAttrTokenIDSecureEnclave as String,
              let publicKey = SecKeyCopyPublicKey(key),
              let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data?,
              point.count == 65, point.first == 4 else { throw LocalError.file }
        self.key = key
        self.point = point
        var nonce = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, nonce.count, &nonce) == errSecSuccess else { throw LocalError.file }
        challenge = nonce.map { String(format: "%02x", $0) }.joined()
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        mailbox = try ListeningMailbox(base: base, challenge: challenge, point: point)
    }

    func approval(_ policy: ListeningPolicy) throws -> ListenerReceipt {
        let (data, signature) = try mailbox.read()
        let signed = try ListenerReceipt(data, signature: signature, approval: policy.approval,
                                         device: point, challenge: challenge, host: policy.host)
        try mailbox.clear()
        return signed
    }
}

// Expiry is terminal for a visit. Once observed, a wall-clock adjustment
// cannot make the previous challenge or signed grant available again.
struct ListeningDeadline {
    private let start: ContinuousClock.Instant
    private let wall: Date
    private var retired = false

    init(wall: Date, start: ContinuousClock.Instant) {
        self.wall = wall
        self.start = start
    }

    mutating func admit(_ grant: ListenerLifetime?, at date: Date = Date(),
                        now: ContinuousClock.Instant = .now) -> Bool {
        guard !retired, now >= start, date >= wall else { retired = true; return false }
        if let grant {
            retired = !grant.valid(grant.end, wall: date, now: now)
        } else {
            retired = now >= start.advanced(by: .seconds(300)) || date.timeIntervalSince(wall) >= 300
        }
        return !retired
    }
}

// One visit, at most one read in progress. The clock must keep ticking
// even while the file worker or certificate evaluation is blocked.
@MainActor
final class ListeningArrival {
    private enum State { case waiting, reading, finished }
    private var state = State.waiting

    func cancel() { state = .finished }

    @discardableResult
    func poll<Reply: Sendable>(on worker: ListenerWorker, read: @escaping @Sendable () throws -> Reply,
                               finish: @escaping @MainActor (Reply?) -> Void) -> Task<Void, Never>? {
        guard state == .waiting else { return nil }
        state = .reading
        return Task { [weak self] in
            guard self?.state == .reading else { return }
            let reply: Reply?
            do {
                reply = try await worker.run(read)
            } catch ListeningMailbox.Pending.missing {
                if self?.state == .reading { self?.state = .waiting }
                return
            } catch { reply = nil }
            guard self?.state == .reading else { return }
            self?.state = .finished
            finish(reply)
        }
    }
}

@MainActor @Observable
final class ListenerAccess {
    enum State { case idle, preparing, waiting, approved, failed }
    // Publication order must match selection order across separate sheets.
    // A canceled older visit can never overwrite a newer request.
    private static let requests = ListenerWorker()
    private let arrival = ListeningArrival()
    private let current = OSAllocatedUnfairLock(initialState: true)
    private let policy = ListeningPolicy.installed()
    private var visit: ListeningVisit?
    private var lifetime: ListenerLifetime?
    @ObservationIgnored private var deadline: ListeningDeadline?
    @ObservationIgnored private var expiry: Task<Void, Never>?
    private(set) var state = State.idle
    private(set) var receipt: ListenerReceipt?
    var host: String? { policy?.host }
    var bookmark: ServerBookmark? {
        policy.map { ServerBookmark(host: $0.host, approval: $0.approval) }
    }

    func request() async {
        guard state == .idle, policy != nil else { return }
        state = .preparing
        do {
            let pending = try await Self.requests.run { [current] in
                guard current.withLock({ $0 }) else { throw CancellationError() }
                let value = try ListeningVisit()
                guard current.withLock({ $0 }) else { throw CancellationError() }
                try value.mailbox.publish()
                return value
            }
            guard !Task.isCancelled, state == .preparing else {
                discard(pending.mailbox)
                cancel()
                return
            }
            visit = pending
            deadline = ListeningDeadline(wall: pending.wall, start: pending.start)
            state = .waiting
            expiry = Task { [weak self] in
                while !Task.isCancelled {
                    guard self?.checkTime() == true else { return }
                    self?.checkApproval()
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                }
            }
        } catch { cancel() }
    }

    private func checkTime() -> Bool {
        guard deadline?.admit(lifetime) == true else { cancel(); return false }
        return true
    }

    private func checkApproval() {
        guard state == .waiting, let policy, let visit else { return }
        arrival.poll(on: Self.requests, read: { try visit.approval(policy) }) { [weak self] signed in
            guard let self, self.state == .waiting else { return }
            guard let signed, self.checkTime(),
                  let window = ListenerLifetime(issued: signed.issued, expires: signed.expires,
                                                anchor: visit.wall, start: visit.start) else { self.cancel(); return }
            self.receipt = signed
            self.lifetime = window
            self.state = .approved
        }
    }

    // Consume before handing out a single channel, including failed opens.
    func take() -> (any ListenerChannel)? {
        guard state == .approved, checkTime(), let visit, let receipt, let lifetime else { return nil }
        cancel()
        return ListenerTransport(receipt, lifetime: lifetime, key: visit.key)
    }

    private func discard(_ mailbox: ListeningMailbox) {
        Task { try? await Self.requests.run { try mailbox.clear() } }
    }

    func cancel() {
        arrival.cancel()
        expiry?.cancel()
        expiry = nil
        deadline = nil
        current.withLock { $0 = false }
        if let visit { discard(visit.mailbox) }
        state = .failed
        receipt = nil
        visit = nil
        lifetime = nil
    }
}

// Only the public point and challenge leave this app. The two approval
// files have run-specific names. All access is serialized with publication.
struct ListeningMailbox: Sendable {
    enum Pending: Error { case missing }
    private let folder: URL
    private let request: Data
    private let receipt: String
    private let signature: String

    init(base: URL, challenge: String, point: Data) throws {
        guard challenge.utf8.count == 32, challenge.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }), point.count == 65, point.first == 4 else { throw LocalError.file }
        folder = base.appendingPathComponent("MPX Listening", isDirectory: true)
        receipt = challenge + ".json"
        signature = challenge + ".der"
        request = try JSONSerialization.data(withJSONObject: ["challenge": challenge,
            "point": point.base64EncodedString()], options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private func directory() throws -> Int32 {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LocalError.file }
        var file = stat()
        guard fstat(fd, &file) == 0, file.st_uid == geteuid(), file.st_mode & 0o077 == 0 else {
            close(fd)
            throw LocalError.file
        }
        return fd
    }

    func publish() throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        let fd = try directory()
        defer { close(fd) }
        var path = folder
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try path.setResourceValues(flags)
        let url = folder.appendingPathComponent("request.json")
        try request.write(to: url, options: [.atomic, .completeFileProtection])
        guard fchmodat(fd, "request.json", 0o600, AT_SYMLINK_NOFOLLOW) == 0,
              try bytes(fd, "request.json", limit: 512) == request else { throw LocalError.file }
    }

    private func bytes(_ directory: Int32, _ name: String, limit: Int) throws -> Data {
        let fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 && errno == ENOENT && name != "request.json" { throw Pending.missing }
        guard fd >= 0 else { throw LocalError.file }
        defer { close(fd) }
        var file = stat()
        guard fstat(fd, &file) == 0, file.st_uid == geteuid(), file.st_nlink == 1,
              file.st_mode & S_IFMT == S_IFREG, file.st_mode & 0o077 == 0,
              file.st_size > 0, file.st_size <= limit,
              let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: limit + 1),
              data.count == file.st_size else { throw LocalError.file }
        #if os(iOS)
        let info = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path)
        guard info[.protectionKey] as? FileProtectionType == .complete else { throw LocalError.file }
        #endif
        return data
    }

    func read() throws -> (Data, Data) {
        let fd = try directory()
        defer { close(fd) }
        guard try bytes(fd, "request.json", limit: 512) == request else { throw LocalError.file }
        return try (bytes(fd, receipt, limit: 51_200), bytes(fd, signature, limit: 72))
    }

    func clear() throws {
        let fd = try directory()
        defer { close(fd) }
        // A late close may only remove its own disposable leaves.
        var names = [receipt, signature]
        if (try? bytes(fd, "request.json", limit: 512)) == request { names.append("request.json") }
        for name in names {
            var file = stat()
            if fstatat(fd, name, &file, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                throw LocalError.file
            }
            guard file.st_uid == geteuid(), file.st_nlink == 1, file.st_mode & S_IFMT == S_IFREG,
                  unlinkat(fd, name, 0) == 0 else { throw LocalError.file }
        }
    }
}
