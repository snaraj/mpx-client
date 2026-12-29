import AVFoundation

// The actor prepares bounded chunks away from the interface and audio callback.
// One reader per play/seek operation owns its own Rust file position.
actor Decoder {
    private enum Source {
        case local(UInt64)
        case preview(LocalFLAC, UUID)
        case listener(ListenerStream, UUID)
    }
    private let source: Source
    private var frame: UInt64
    // The unplayed part of one range belongs to exactly one attempt.
    private var firstRead = true
    private var reading = false
    private var remainder = ArraySlice<UInt8>()
    let format: Format

    init(path: URL, format: Format, start: UInt64) throws {
        let stream = mpx_wave_open(path.path)
        guard stream != 0 else { throw LocalError.file }
        guard (try? Format(handle: stream)) == format, mpx_wave_seek(stream, start) else {
            mpx_wave_close(stream)
            throw LocalError.format
        }
        self.source = .local(stream)
        self.frame = start
        self.format = format
    }

    init(preview: LocalFLAC, start: UInt64) {
        source = .preview(preview, preview.attempt)
        format = preview.format
        frame = start
    }

    init(stream: ListenerStream, start: UInt64) {
        source = .listener(stream, stream.recording.attempt)
        format = stream.format
        frame = start
    }

    deinit {
        if case .local(let handle) = source { mpx_wave_close(handle) }
    }

    private func read(_ stream: ListenerStream, _ attempt: UUID, batch: Bool) async throws -> [UInt8] {
        guard !reading, !Task.isCancelled, stream.recording.active,
              stream.recording.attempt == attempt else { throw CancellationError() }
        reading = true
        defer { reading = false }
        let data = try await stream.read(frame: frame, attempt: attempt, batch: batch)
        guard !Task.isCancelled, stream.recording.active,
              stream.recording.attempt == attempt else { throw CancellationError() }
        return data
    }

    // Do not advance the cursor until next() consumes a block. A second
    // request must wait until this entire range has been consumed.
    func readAhead() async throws {
        guard case .listener(let stream, let attempt) = source,
              stream.recording.row.mime == "audio/wav", remainder.isEmpty, frame < format.frames else { return }
        let data = try await read(stream, attempt, batch: true)
        remainder = data[...]
    }

    func next() async throws -> sending AVAudioPCMBuffer {
        let channels = Int(format.channels)
        let width = Int(format.bits / 8)
        let capacity = Int(format.rate / 10)
        let bytes: [UInt8]
        let count: Int
        switch source {
        case .local(let handle):
            var data = [UInt8](repeating: 0, count: channels * width * capacity)
            count = data.withUnsafeMutableBufferPointer {
                Int(mpx_wave_read(handle, $0.baseAddress, UInt32($0.count)))
            }
            bytes = data
        case .preview(let preview, let attempt):
            bytes = try await preview.read(frame: frame, attempt: attempt)
            count = bytes.count / (channels * width)
            frame += UInt64(count)
        case .listener(let stream, let attempt):
            let block = capacity * channels * width
            if remainder.isEmpty {
                let data = try await read(stream, attempt, batch: firstRead)
                firstRead = false
                if data.count > block {
                    remainder = data.dropFirst(block)
                    bytes = Array(data.prefix(block))
                } else {
                    bytes = data
                }
            } else {
                guard !Task.isCancelled, stream.recording.active,
                      stream.recording.attempt == attempt else { throw CancellationError() }
                bytes = Array(remainder.prefix(block))
                remainder = remainder.count > block ? remainder.dropFirst(block) : []
            }
            count = bytes.count / (channels * width)
            frame += UInt64(count)
        }
        guard count > 0, count <= capacity,
              let pcm = AVAudioFormat(standardFormatWithSampleRate: Double(format.rate),
                                      channels: UInt32(channels)),
              let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: UInt32(count)),
              let output = buffer.floatChannelData else { throw LocalError.format }
        buffer.frameLength = UInt32(count)
        guard mpx_pcm_planar(bytes, UInt32(count * channels * width), format.bits, UInt32(count),
                             output[0], channels == 2 ? output[1] : nil) else { throw LocalError.format }
        return buffer
    }
}

@MainActor
protocol PlaybackOutput: AnyObject {
    var position: Double? { get }
    func stop(discardGraph: Bool)
    func play(path: URL, format: Format, seconds: Double, notify: @escaping (Output.Event) -> Void)
}

@MainActor
protocol ListenerOutput: AnyObject {
    var position: Double? { get }
    func stop(discardGraph: Bool)
    func play(stream: ListenerStream, seconds: Double, notify: @escaping (Output.Event) -> Void)
}

@MainActor
final class Output: PlaybackOutput, ListenerOutput, PreviewOutput, PlaybackCaptureTarget {
    enum Event { case started(String), ended, failed }
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var id = UUID()
    private var reader: Decoder?
    private var preview: LocalFLAC?
    private var previewAttempt: UUID?
    private var recording: ListenerRecording?
    private var filling = false
    private var started = false
    private var queued = 0
    private var sent: UInt64 = 0
    private var start: UInt64 = 0
    private var rate: UInt32 = 1
    private var frames: UInt64 = 0
    private var event: ((Event) -> Void)?
    private var observedProgress = false
    private var observedLow = false
    var attempt: PlaybackAttempt? {
        didSet {
            observedProgress = false
            observedLow = false
        }
    }

    func attachCapture(for token: UUID, make: () -> PlaybackAttempt?) {
        guard id == token else { return }
        attempt = make()
    }

    var position: Double? {
        guard let node, let sample = Self.renderedSample(node.lastRenderTime,
                                                        convert: node.playerTime(forNodeTime:)) else { return nil }
        let cursor = min(start + UInt64(max(0, sample)), sent)
        return Double(cursor) / Double(rate)
    }

    static func renderedSample(_ time: AVAudioTime?, convert: (AVAudioTime) -> AVAudioTime?) -> AVAudioFramePosition? {
        // Before the first render, the node can supply a time with neither clock
        // initialized. Passing it to playerTime raises an Objective-C exception.
        guard let time, time.isSampleTimeValid || time.isHostTimeValid,
              let played = convert(time), played.isSampleTimeValid else { return nil }
        return played.sampleTime
    }

    func stop(discardGraph: Bool = false) {
        id = UUID()
        attempt = nil
        event = nil
        // Detach before calling into the system. A reentrant notification
        // must never stop or query the same node twice.
        let previousNode = node
        let previousEngine = engine
        engine = nil
        node = nil
        reader = nil
        preview?.cancelPending()
        preview = nil
        previewAttempt = nil
        recording?.cancelPending()
        recording = nil
        queued = 0
        started = false
        filling = false
        if !discardGraph {
            previousNode?.stop()
            previousEngine?.stop()
        }
    }

    func play(path: URL, format: Format, seconds: Double, notify: @escaping (Event) -> Void) {
        begin(format: format, seconds: seconds, notify: notify) { first in
            try await Task.detached(priority: .userInitiated) {
                try Decoder(path: path, format: format, start: first)
            }.value
        }
    }

    func play(stream: ListenerStream, seconds: Double, notify: @escaping (Event) -> Void) {
        recording = stream.recording
        begin(format: stream.format, seconds: seconds, notify: notify) { first in
            Decoder(stream: stream, start: first)
        }
    }

    func play(preview: LocalFLAC, seconds: Double, notify: @escaping (Event) -> Void) {
        attempt = PlaybackJournal.shared.begin()
        self.preview = preview
        previewAttempt = preview.attempt
        begin(format: preview.format, seconds: seconds, notify: notify) { first in
            Decoder(preview: preview, start: first)
        }
    }

    private func begin(format: Format, seconds: Double, notify: @escaping (Event) -> Void,
                       open: @escaping @MainActor (UInt64) async throws -> Decoder) {
        // The player retires the old graph before changing the queue.
        // No implicit stop here can swallow a synchronous interruption.
        let token = UUID()
        id = token
        event = notify
        // The standalone FLAC preview has no queue or listener attempt owner.
        if preview != nil { PlaybackJournal.shared.follow(self, playback: token) }
        attempt?.record(.open, .pending)
        rate = format.rate
        frames = format.frames
        let first = format.startFrame(at: seconds)
        start = first
        sent = start
        Task { [self] in
            var stage = PlaybackStage.open
            do {
                let stream = try await open(first)
                guard id == token else { return }
                attempt?.record(.open)
                stage = .ready
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback)
                // Session changes may deliver a route notification inline.
                guard id == token else { return }
                try session.setActive(true)
                guard id == token else { return }
                #endif
                // AVAudioPlayerNode raises an Objective-C exception if system
                // audio components are unavailable (for example in a build sandbox).
                var component = AudioComponentDescription(componentType: kAudioUnitType_Generator,
                    componentSubType: kAudioUnitSubType_ScheduledSoundPlayer,
                    componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
                guard AudioComponentFindNext(nil, &component) != nil else { throw LocalError.output }
                let engine = AVAudioEngine()
                let destination = engine.outputNode.outputFormat(forBus: 0)
                guard destination.channelCount > 0, destination.sampleRate > 0 else { throw LocalError.output }
                let node = AVAudioPlayerNode()
                guard let input = AVAudioFormat(standardFormatWithSampleRate: Double(rate),
                                                channels: UInt32(format.channels)) else { throw LocalError.output }
                engine.attach(node)
                engine.connect(node, to: engine.mainMixerNode, format: input)
                self.node = node
                self.engine = engine
                reader = stream
                attempt?.record(.ready)
                fill(token)
            } catch {
                if id == token {
                    attempt?.record(stage, .failed)
                    finish(.failed)
                }
            }
        }
    }

    private func admits(_ blocks: Int) -> Bool {
        preview?.attempt == previewAttempt && recording?.admits(blocks) != false
    }

    private func fill(_ token: UUID) {
        guard token == id, !filling, let reader, let engine, let node else { return }
        filling = true
        Task { [self] in
            var stage = PlaybackStage.read
            do {
                while token == id && queued < 4 && sent < frames {
                    stage = .read
                    if sent == start { attempt?.record(.read, .pending) }
                    let buffer = try await reader.next()
                    guard token == id else { return }
                    if sent == start { attempt?.record(.first) }
                    stage = .admission
                    guard admits(queued + 1) else { throw LocalError.file }
                    sent += UInt64(buffer.frameLength)
                    queued += 1
                    node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                        Task { @MainActor in self?.completed(token) }
                    }
                }
                guard token == id else { return }
                stage = .admission
                guard admits(queued) else { throw LocalError.file }
                filling = false
                stage = .engine
                if started {
                    // An interrupted engine must not be restarted by a late refill.
                    guard engine.isRunning else { throw LocalError.output }
                } else {
                    stage = .start
                    try engine.start()
                    guard token == id else { return }
                    stage = .admission
                    guard admits(queued) else { throw LocalError.file }
                    started = true
                    node.play()
                    if token == id { attempt?.record(.start, queued: queued) }
                    let out = engine.outputNode.outputFormat(forBus: 0)
                    event?(.started("Float32 mix → \(Int(out.sampleRate)) Hz · \(out.channelCount) ch"))
                }
                // Use the time already queued to cover the next exchange.
                // Completions can run during the read, including starvation.
                if token == id, queued == 4, sent < frames, recording?.row.mime == "audio/wav" {
                    filling = true
                    stage = .refill
                    try await reader.readAhead()
                    guard token == id else { return }
                    filling = false
                    if queued < 4 { fill(token) }
                }
            } catch {
                if id == token {
                    attempt?.record(stage, error is CancellationError ? .cancelled : .failed, queued: queued)
                    finish(.failed)
                }
            }
        }
    }

    private func completed(_ token: UUID) {
        guard id == token else { return }
        guard engine?.isRunning == true else {
            attempt?.record(.engine, .failed)
            finish(.failed)
            return
        }
        queued -= 1
        if let attempt {
            if !observedProgress {
                observedProgress = true
                attempt.record(.progress, queued: queued)
            }
            if sent < frames && queued == 1 && !observedLow {
                observedLow = true
                attempt.record(.low, queued: 1)
            }
            if queued == 0 && sent < frames {
                attempt.record(.empty, .failed, queued: 0)
                if filling { attempt.record(.refill, .pending) }
            }
        }
        if let preview, preview.attempt != previewAttempt || (queued == 0 && sent < frames) {
            if preview.attempt != previewAttempt { attempt?.record(.session, .unavailable) }
            finish(.failed)
        } else if let recording, !recording.active || (queued == 0 && sent < frames) {
            if !recording.active { attempt?.record(.session, .unavailable) }
            finish(.failed)
        } else if queued == 0 && sent == frames {
            attempt?.record(.drain, queued: 0)
            finish(.ended)
        }
        else { fill(token) }
    }

    private func finish(_ result: Event) {
        let notify = event
        stop()
        notify?(result)
    }
}
