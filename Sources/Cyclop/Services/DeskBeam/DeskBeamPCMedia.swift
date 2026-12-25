import AVFoundation
import CyclopLogic

/// Open PC's picture: access units from the socket into a display layer
/// that decodes them in hardware and shows each one as soon as it can.
///
/// Fed on the server's queue, reset from the main thread; the layer itself
/// belongs to the window.
final class DeskBeamPCVideo: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    /// The decoder lost its footing. Called on the server's queue.
    var onNeedsKeyframe: (() -> Void)?

    /// Taken once: the renderer may be fed off the main thread, the layer
    /// may not be touched there.
    private let renderer: AVSampleBufferVideoRenderer
    private let lock = NSLock()
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Data] = []
    private var isHEVC = false
    private var lastRequest = DispatchTime(uptimeNanoseconds: 0)

    @MainActor init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = CGColor(gray: 0, alpha: 1)
        renderer = layer.sampleBufferRenderer
    }

    /// A new session starts from nothing.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        format = nil
        parameterSets = []
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    func enqueue(_ message: Data, hevc: Bool) {
        guard let header = DeskBeamFrameHeader(data: message) else { return }
        let unit = DeskBeamAnnexB.parse(message.dropFirst(DeskBeamFrameHeader.size), hevc: hevc)
        lock.lock()
        defer { lock.unlock() }
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            format = nil
            parameterSets = []
        }
        if !unit.parameterSets.isEmpty, format == nil || hevc != isHEVC || unit.parameterSets != parameterSets {
            format = Self.makeFormat(unit.parameterSets, hevc: hevc)
            parameterSets = unit.parameterSets
            isHEVC = hevc
        }
        // After a flush, or a codec switch, only a keyframe starts a picture.
        guard let format, hevc == isHEVC, !unit.sample.isEmpty else { return requestKeyframe() }
        guard let sample = Self.makeSample(unit.sample, format: format, isKeyframe: header.isKeyframe) else { return }
        renderer.enqueue(sample)
    }

    /// At most two a second: a keyframe is large, and each delta that
    /// arrives before it would ask again.
    private func requestKeyframe() {
        let now = DispatchTime.now()
        guard now.uptimeNanoseconds - lastRequest.uptimeNanoseconds > 500_000_000 else { return }
        lastRequest = now
        onNeedsKeyframe?()
    }

    private static func makeFormat(_ sets: [Data], hevc: Bool) -> CMVideoFormatDescription? {
        var format: CMFormatDescription?
        // Copied into buffers that stay put for the call.
        let buffers = sets.map { set -> UnsafeMutableBufferPointer<UInt8> in
            let buffer = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: set.count)
            _ = buffer.initialize(from: set)
            return buffer
        }
        defer { buffers.forEach { $0.deallocate() } }
        let pointers = buffers.map { UnsafePointer($0.baseAddress!) }
        let sizes = buffers.map(\.count)
        let status = hevc
            ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            : CMVideoFormatDescriptionCreateFromH264ParameterSets(
                allocator: nil, parameterSetCount: sets.count, parameterSetPointers: pointers,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        if status != noErr { NSLog("Cyclop: DeskBeam cannot read the PC's %@ format (%d)", hevc ? "HEVC" : "H.264", status) }
        return format
    }

    private static func makeSample(_ data: Data, format: CMVideoFormatDescription, isKeyframe: Bool) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == noErr, let block,
              data.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }) == noErr
        else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var size = data.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        ) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let first = attachments.first {
            // No clock to follow: the newest picture is the right one.
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
            if !isKeyframe { first[kCMSampleAttachmentKey_NotSync] = true }
        }
        return sample
    }
}

/// Open PC's sound: small PCM packets, played a few tens of milliseconds
/// behind — enough for Wi-Fi's jitter, little enough to match the picture.
///
/// Everything runs on its own queue: starting the engine can take a while,
/// and the picture must not wait for it.
final class DeskBeamPCAudio: @unchecked Sendable {
    /// Silence put ahead of the first packet, and again after a gap.
    private static let cushion = 0.04
    /// More than this waiting means the network caught up in one go; the
    /// excess is dropped, or every hiccup would add to the delay for good.
    private static let limit = 0.16

    private let queue = DispatchQueue(label: "com.cyclop.deskbeam.pcaudio", qos: .userInteractive)
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var queued = 0.0
    /// Tells buffers of a stopped player, which complete late, from current ones.
    private var generation = 0
    private var observer: NSObjectProtocol?

    func play(_ packet: Data) {
        queue.async { self.schedule(packet) }
    }

    func stop() {
        queue.async { self.tearDown() }
    }

    private func schedule(_ packet: Data) {
        guard let header = DeskBeamAudioHeader(data: packet), header.format == DeskBeamAudioHeader.formatInt16LE,
              (1...2).contains(header.channels), (8000...48000).contains(header.sampleRate) else { return }
        let channels = Int(header.channels)
        let frames = (packet.count - DeskBeamAudioHeader.size) / (2 * channels)
        guard frames > 0, frames <= Int(header.sampleRate) else { return }
        if format?.sampleRate != Double(header.sampleRate) || format?.channelCount != AVAudioChannelCount(channels) {
            tearDown()
            format = AVAudioFormat(standardFormatWithSampleRate: Double(header.sampleRate), channels: AVAudioChannelCount(channels))
        }
        guard let format, start(format), queued < Self.limit else { return }
        if queued <= 0 {
            append(frames: Int(Self.cushion * format.sampleRate), format: format) { _, _ in }
        }
        append(frames: frames, format: format) { output, count in
            packet.dropFirst(DeskBeamAudioHeader.size).withUnsafeBytes { raw in
                for frame in 0..<count {
                    for channel in 0..<channels {
                        let sample = raw.loadUnaligned(fromByteOffset: (frame * channels + channel) * 2, as: Int16.self)
                        output[channel][frame] = Float(Int16(littleEndian: sample)) / 32768
                    }
                }
            }
        }
    }

    private func append(frames: Int, format: AVAudioFormat, fill: (UnsafePointer<UnsafeMutablePointer<Float>>, Int) -> Void) {
        guard let player, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let output = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<Int(format.channelCount) { output[channel].update(repeating: 0, count: frames) }
        fill(output, frames)
        let seconds = Double(frames) / format.sampleRate
        let generation = self.generation
        queued += seconds
        player.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard self.generation == generation else { return }
                // Sums of fractions never quite reach zero.
                self.queued = self.queued - seconds < 0.001 ? 0 : self.queued - seconds
            }
        }
    }

    private func start(_ format: AVAudioFormat) -> Bool {
        if let engine, engine.isRunning { return true }
        tearDown(keepFormat: true)
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            NSLog("Cyclop: DeskBeam cannot play the PC's sound: \(error.localizedDescription)")
            return false
        }
        player.play()
        self.engine = engine
        self.player = player
        // Headphones plugged in or out stop the engine; the next packet
        // starts a new one on the new device.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.queue.async { self.tearDown(keepFormat: true) }
        }
        return true
    }

    private func tearDown(keepFormat: Bool = false) {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        queued = 0
        generation += 1
        if !keepFormat { format = nil }
    }
}
