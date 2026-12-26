import AVFoundation

// The actor prepares bounded chunks away from the interface and audio callback.
// One reader per play/seek operation owns its own Rust file position.
actor Decoder {
    let handle: UInt64
    let format: Format

    init(path: URL, format: Format, start: UInt64) throws {
        let stream = mpx_wave_open(path.path)
        guard stream != 0 else { throw LocalError.file }
        guard (try? Format(handle: stream)) == format, mpx_wave_seek(stream, start) else {
            mpx_wave_close(stream)
            throw LocalError.format
        }
        self.handle = stream
        self.format = format
    }

    deinit { mpx_wave_close(handle) }

    func next() throws -> sending AVAudioPCMBuffer {
        let channels = Int(format.channels)
        let width = Int(format.bits / 8)
        let capacity = Int(format.rate / 10)
        var bytes = [UInt8](repeating: 0, count: channels * width * capacity)
        let count = bytes.withUnsafeMutableBufferPointer {
            mpx_wave_read(handle, $0.baseAddress, UInt32($0.count))
        }
        guard count > 0, count <= capacity,
              let pcm = AVAudioFormat(standardFormatWithSampleRate: Double(format.rate),
                                      channels: UInt32(channels)),
              let buffer = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: UInt32(count)),
              let output = buffer.floatChannelData else { throw LocalError.format }
        buffer.frameLength = UInt32(count)
        // Left-align signed little-endian PCM. Float32 represents every source
        // integer exactly at the supported 16 and 24 bit depths.
        for frame in 0..<Int(count) {
            for channel in 0..<channels {
                let offset = (frame * channels + channel) * width
                var value = Int32(bytes[offset + width - 1]) << 24
                value |= Int32(bytes[offset + width - 2]) << 16
                if width == 3 { value |= Int32(bytes[offset]) << 8 }
                output[channel][frame] = Float(value) / 2147483648
            }
        }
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
final class Output: PlaybackOutput {
    enum Event { case started(String), ended, failed }
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var id = UUID()
    private var reader: Decoder?
    private var filling = false
    private var started = false
    private var queued = 0
    private var sent: UInt64 = 0
    private var start: UInt64 = 0
    private var rate: UInt32 = 1
    private var frames: UInt64 = 0
    private var event: ((Event) -> Void)?

    var position: Double? {
        guard let node, let time = node.lastRenderTime, let played = node.playerTime(forNodeTime: time)
            else { return nil }
        let cursor = min(start + UInt64(max(0, played.sampleTime)), sent)
        return Double(cursor) / Double(rate)
    }

    func stop(discardGraph: Bool = false) {
        id = UUID()
        event = nil
        // Detach before calling into the system. A reentrant notification
        // must never stop or query the same node twice.
        let previousNode = node
        let previousEngine = engine
        engine = nil
        node = nil
        reader = nil
        queued = 0
        started = false
        filling = false
        if !discardGraph {
            previousNode?.stop()
            previousEngine?.stop()
        }
    }

    func play(path: URL, format: Format, seconds: Double, notify: @escaping (Event) -> Void) {
        // The player retires the old graph before changing the queue.
        // No implicit stop here can swallow a synchronous interruption.
        let token = UUID()
        id = token
        event = notify
        rate = format.rate
        frames = format.frames
        let first = min(UInt64(max(0, seconds) * Double(rate)), frames - 1)
        start = first
        sent = start
        Task { [self] in
            do {
                let stream = try await Task.detached(priority: .userInitiated) {
                    try Decoder(path: path, format: format, start: first)
                }.value
                guard id == token else { return }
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
                fill(token)
            } catch {
                if id == token { finish(.failed) }
            }
        }
    }

    private func fill(_ token: UUID) {
        guard token == id, !filling, let reader, let engine, let node else { return }
        filling = true
        Task { [self] in
            do {
                while token == id && queued < 4 && sent < frames {
                    let buffer = try await reader.next()
                    guard token == id else { return }
                    sent += UInt64(buffer.frameLength)
                    queued += 1
                    node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                        Task { @MainActor in self?.completed(token) }
                    }
                }
                guard token == id else { return }
                filling = false
                if started {
                    // An interrupted engine must not be restarted by a late refill.
                    guard engine.isRunning else { throw LocalError.output }
                } else {
                    try engine.start()
                    guard token == id else { return }
                    started = true
                    node.play()
                    let out = engine.outputNode.outputFormat(forBus: 0)
                    event?(.started("Float32 mix → \(Int(out.sampleRate)) Hz · \(out.channelCount) ch"))
                }
            } catch {
                if id == token { finish(.failed) }
            }
        }
    }

    private func completed(_ token: UUID) {
        guard id == token else { return }
        guard engine?.isRunning == true else { finish(.failed); return }
        queued -= 1
        if queued == 0 && sent == frames { finish(.ended) }
        else { fill(token) }
    }

    private func finish(_ result: Event) {
        let notify = event
        stop()
        notify?(result)
    }
}
