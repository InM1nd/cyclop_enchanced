import CoreMedia
import CyclopLogic
import Foundation
import os
import ScreenCaptureKit
import VideoToolbox

/// One display in, header-prefixed HEVC (Main or Main 10) or H.264 Annex B access units out — and,
/// when asked, the Mac's system audio as header-prefixed PCM.
///
/// ScreenCaptureKit hands frames to `queue`, they are encoded there, and
/// VideoToolbox calls back with the compressed units on its own thread.
/// Audio arrives on `audioQueue` and never touches the video state. Capture
/// only runs between `start` and `stop` — the server alone costs nothing.
final class DeskBeamCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case displayNotFound
        case encoder(OSStatus)

        var errorDescription: String? {
            switch self {
            case .displayNotFound: return localized("The selected display is no longer available.")
            case .encoder(let status): return localized("The video encoder could not start (%ld).", Int(status))
            }
        }
    }

    /// The codec string (`hvc1…`/`avc1…`), its family (`hevc10`/`hevc`/`h264`),
    /// size and frame rate to announce before the next keyframe.
    var onConfig: ((_ codec: String, _ codecType: String, _ width: Int, _ height: Int, _ fps: Int) -> Void)?
    /// A complete frame: 13-byte header, then Annex B. `isRecovery`: a P
    /// frame off an acknowledged long-term reference, asked for by
    /// `forceRecovery` — it decodes after dropped frames, like a keyframe.
    var onFrame: ((_ frame: Data, _ isKeyframe: Bool, _ isRecovery: Bool) -> Void)?
    /// A complete audio packet: 13-byte header, then interleaved Int16LE.
    var onAudio: ((_ packet: Data) -> Void)?
    /// The system stopped the stream on its own (display gone, permission pulled).
    var onStopped: ((Error) -> Void)?

    /// HEVC average bitrate: wired (Ethernet, USB-C/Thunderbolt bridge)
    /// or anything else. Wi-Fi gets smaller keyframes — less airtime per IDR.
    static let wiredBitrate = 65_000_000
    static let wirelessBitrate = 40_000_000
    /// A TV shares its Wi-Fi with the Mac's: 1440p at 30 Mbps held 60 fps
    /// on a TCL Google TV, 4K at 60 Mbps did not.
    static let tvBitrate = 30_000_000
    /// Pictures a TV's decoder has to keep. Low-latency mode asks for as
    /// many as the level allows, 12 at 1440p: legal, and a PC's GPU does
    /// it, but the TCL's MediaTek decoder refuses the whole stream. With 4
    /// it plays, and long-term references still repair a dropped stretch.
    static let tvReferences = 4

    /// Public and persisted, unlike `NSLog`'s arguments: what was really
    /// captured and encoded has to be readable from `log show`.
    private static let log = Logger(subsystem: "com.cyclop.app", category: "DeskBeam")

    static let sampleRate = 48000
    static let channelCount = 2

    private let queue = DispatchQueue(label: "com.cyclop.deskbeam.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "com.cyclop.deskbeam.audio", qos: .userInteractive)
    private var stream: SCStream?
    /// What the stream was started with, for switching audio on and off live.
    private var config: SCStreamConfiguration?
    /// Gates packets the moment audio is switched off, before the stream
    /// itself has caught up.
    private let audioEnabled = OSAllocatedUnfairLock(initialState: false)
    /// Host time both clocks count from, so the viewer can line sound up
    /// with picture. Written before capture starts, only read after.
    private var origin = CMTime.zero
    private var session: VTCompressionSession?
    /// The last captured picture. ScreenCaptureKit sends nothing while the
    /// screen is still, so a viewer that joins then would wait on a keyframe
    /// until the mouse moved — this gets re-encoded instead.
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS = CMTime.invalid
    private var forceKey = true
    /// Next frame repairs the viewer's picture from an acknowledged LTR.
    private var recover = false
    /// The rate this capture was started at; written before capture starts.
    private var fps = 60
    /// `hevc10`, `hevc` or `h264`, and whether the encoder took `EnableLTR`;
    /// written before capture starts.
    private var codecType = "h264"
    private var ltrEnabled = false
    /// From the encoder's callbacks, `queue` and the server's acks alike.
    private let ltr = OSAllocatedUnfairLock(initialState: DeskBeamLTRTracker())

    // Touched only from VideoToolbox's output callbacks, which are serial.
    private var seq: UInt32 = 0
    /// Diagnostics since the last log: frames VideoToolbox dropped, IDRs sent.
    private var droppedFrames = 0
    private var keyframes = 0
    private var lastDiagnostics = ContinuousClock.now

    /// `waitForDisplay`: the display was only just created — a virtual one
    /// — and ScreenCaptureKit lists it a moment later than CoreGraphics.
    /// `hevc`/`hevc10`: the viewer decodes it (protocol §2: hevc10 first).
    /// Returns the codec family actually used — `"hevc"` when Main 10 was
    /// refused, `"h264"` when HEVC was. `showsCursor`:
    /// off while the PC controls the Mac and draws its own pointer.
    /// `bitrate`: HEVC's average; H.264 keeps its own. `references`: the most
    /// pictures HEVC may refer to, nil for the encoder's choice.
    @discardableResult
    func start(display displayID: CGDirectDisplayID, targetSize: (width: Int, height: Int), fps: Int, audio: Bool, hevc: Bool, hevc10: Bool, showsCursor: Bool, bitrate: Int, references: Int?, waitForDisplay: Bool = false) async throws -> String {
        await stop()
        var display: SCDisplay?
        let deadline = Date().addingTimeInterval(waitForDisplay ? 3 : 0)
        repeat {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            display = content.displays.first(where: { $0.displayID == displayID })
            if display == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        } while display == nil && Date() < deadline
        guard let display else { throw CaptureError.displayNotFound }
        Self.log.notice("""
            Capturing display \(displayID, privacy: .public): SCDisplay \(display.width, privacy: .public)x\(display.height, privacy: .public), \
            frame \(Int(display.frame.width), privacy: .public)x\(Int(display.frame.height), privacy: .public), \
            encoding \(targetSize.width, privacy: .public)x\(targetSize.height, privacy: .public)
            """)

        let config = SCStreamConfiguration()
        config.width = targetSize.width
        config.height = targetSize.height
        // Retina pixels, scaled down by ScreenCaptureKit when the PC is
        // smaller, rather than point-sized pixels scaled up.
        config.captureResolution = .best
        config.scalesToFit = true
        // Matches the 709 tags the encoder writes into the stream.
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.showsCursor = showsCursor
        // Fewer surfaces in the pool, less time a frame waits in it.
        config.queueDepth = 4
        config.capturesAudio = audio
        config.sampleRate = Self.sampleRate
        config.channelCount = Self.channelCount
        // Cyclop's own sounds stay on the Mac.
        config.excludesCurrentProcessAudio = true
        audioEnabled.withLock { $0 = audio }

        var codecType = try queue.sync {
            origin = CMClockGetTime(CMClockGetHostTimeClock())
            seq = 0
            droppedFrames = 0
            keyframes = 0
            lastDiagnostics = .now
            forceKey = true
            recover = false
            ltr.withLock { $0.reset() }
            lastPixelBuffer = nil
            lastPTS = .invalid
            self.fps = fps
            let made = try Self.makeSession(width: targetSize.width, height: targetSize.height, fps: fps, hevc: hevc, hevc10: hevc10, bitrate: bitrate, references: references)
            session = made.session
            self.codecType = made.codecType
            ltrEnabled = made.ltr
            return made.codecType
        }

        // 10-bit capture for Main 10. ScreenCaptureKit does not list x420
        // among its formats: if it refuses, 420v into an 8-bit session —
        // fed 420v, a Main 10 session quietly writes a Main SPS (measured
        // on an M5), which the viewer must not be told is 10-bit.
        let formats = codecType == "hevc10"
            ? [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            : [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        let filter = SCContentFilter(display: display, excludingWindows: [])
        var started: SCStream?
        for format in formats {
            config.pixelFormat = format
            let stream = SCStream(filter: filter, configuration: config, delegate: self)
            do {
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                // Always attached: audio switched on mid-stream only flips the config.
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
                try await stream.startCapture()
                started = stream
                break
            } catch {
                try? stream.removeStreamOutput(self, type: .screen)
                try? stream.removeStreamOutput(self, type: .audio)
                guard format != formats.last else {
                    queue.sync { teardownSession() }
                    throw error
                }
                Self.log.error("Capture refused pixel format \(Self.fourCC(format), privacy: .public) (\(error.localizedDescription, privacy: .public)), trying 8-bit")
                codecType = try queue.sync {
                    teardownSession()
                    let made = try Self.makeSession(width: targetSize.width, height: targetSize.height, fps: fps, hevc: true, hevc10: false, bitrate: bitrate, references: references)
                    session = made.session
                    self.codecType = made.codecType
                    ltrEnabled = made.ltr
                    return made.codecType
                }
            }
        }
        guard let stream = started else { throw CaptureError.displayNotFound }
        Self.log.notice("Capture \(codecType, privacy: .public) from \(Self.fourCC(config.pixelFormat), privacy: .public), LTR \(self.ltrEnabled ? "on" : "off", privacy: .public)")
        queue.sync {
            self.stream = stream
            self.config = config
        }
        return codecType
    }

    /// Live: packets stop at once, the system stops capturing sound shortly after.
    func setAudio(_ enabled: Bool) {
        audioEnabled.withLock { $0 = enabled }
        let (stream, config) = queue.sync { (self.stream, self.config) }
        guard let stream, let config, config.capturesAudio != enabled else { return }
        config.capturesAudio = enabled
        stream.updateConfiguration(config) { error in
            if let error { NSLog("Cyclop: DeskBeam could not switch audio: \(error.localizedDescription)") }
        }
    }

    /// Live: the Mac's pointer in the picture, or not — off while the PC
    /// controls the Mac and draws its own, so there is no second, lagging one.
    func setCursorInVideo(_ visible: Bool) {
        let (stream, config) = queue.sync { (self.stream, self.config) }
        guard let stream, let config, config.showsCursor != visible else { return }
        config.showsCursor = visible
        stream.updateConfiguration(config) { error in
            if let error { NSLog("Cyclop: DeskBeam could not switch the cursor: \(error.localizedDescription)") }
        }
    }

    /// Takes the stream and encoder it found, and only those: a stop still
    /// winding down must not tear down a capture started after it.
    func stop() async {
        let (stream, session) = queue.sync { () -> (SCStream?, VTCompressionSession?) in
            let taken = (self.stream, self.session)
            self.stream = nil
            self.config = nil
            self.session = nil
            self.lastPixelBuffer = nil
            return taken
        }
        audioEnabled.withLock { $0 = false }
        if let stream {
            try? await stream.stopCapture()
            try? stream.removeStreamOutput(self, type: .screen)
            try? stream.removeStreamOutput(self, type: .audio)
        }
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
    }

    /// Next frame is an IDR with its parameter sets — new viewer, codec
    /// reset, `request_keyframe` — now, from the last picture, if the
    /// screen is still. LTRs from before it no longer count.
    func forceKeyframe() {
        queue.async {
            self.forceKey = true
            self.recover = false
            self.ltr.withLock { $0.reset() }
            self.reencodeLast()
        }
    }

    /// Frames were dropped under the viewer that is still decoding: a P
    /// frame off an LTR it acknowledged repairs the picture for a fraction
    /// of an IDR's bytes. An IDR when there is no such LTR.
    func forceRecovery() {
        queue.async {
            if self.ltrEnabled { self.recover = true } else { self.forceKey = true }
            self.reencodeLast()
        }
    }

    /// The viewer decoded up to `seq` (protocol §5.2). Any thread.
    func acknowledgeFrame(seq: UInt32) {
        ltr.withLock { $0.acknowledge(seq: seq) }
    }

    /// On `queue`.
    private func reencodeLast() {
        guard let buffer = lastPixelBuffer else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        encode(buffer, pts: lastPTS.isValid && now <= lastPTS ? CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 600)) : now)
    }

    private static func fourCC(_ code: OSType) -> String {
        String(bytes: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: code >> $0) }, encoding: .ascii) ?? "\(code)"
    }

    private func teardownSession() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        lastPixelBuffer = nil
    }

    /// Main 10, else Main, else H.264 — each only if the viewer decodes it.
    private static func makeSession(width: Int, height: Int, fps: Int, hevc: Bool, hevc10: Bool, bitrate: Int, references: Int?) throws -> (session: VTCompressionSession, codecType: String, ltr: Bool) {
        if hevc10 {
            do {
                let made = try makeSession(width: width, height: height, fps: fps, codec: kCMVideoCodecType_HEVC, tenBit: true, bitrate: bitrate, references: references)
                return (made.session, "hevc10", made.ltr)
            } catch {
                log.error("HEVC Main 10 unavailable (\(error.localizedDescription, privacy: .public)), trying 8-bit")
            }
        }
        if hevc || hevc10 {
            do {
                let made = try makeSession(width: width, height: height, fps: fps, codec: kCMVideoCodecType_HEVC, tenBit: false, bitrate: bitrate, references: references)
                return (made.session, "hevc", made.ltr)
            } catch {
                NSLog("Cyclop: DeskBeam HEVC encoder unavailable (\(error.localizedDescription)), using H.264")
            }
        }
        let made = try makeSession(width: width, height: height, fps: fps, codec: kCMVideoCodecType_H264, tenBit: false, bitrate: bitrate, references: references)
        return (made.session, "h264", made.ltr)
    }

    private static func makeSession(width: Int, height: Int, fps: Int, codec: CMVideoCodecType, tenBit: Bool, bitrate: Int, references: Int?) throws -> (session: VTCompressionSession, ltr: Bool) {
        func create(_ spec: [CFString: Any]) -> (OSStatus, VTCompressionSession?) {
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil,
                width: Int32(width),
                height: Int32(height),
                codecType: codec,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &session
            )
            return (status, session)
        }
        // Low-latency rate control is an encoder specification, not a
        // session property. Best effort: retried without it if refused.
        var (status, session) = create([
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
        ])
        if status != noErr || session == nil {
            (status, session) = create([kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true])
        }
        guard status == noErr, let session else { throw CaptureError.encoder(status) }

        let isHEVC = codec == kCMVideoCodecType_HEVC
        // Not best effort for Main 10: an encoder that refuses it would
        // quietly make 8-bit Main while the viewer is told 10-bit.
        let profile = tenBit ? kVTProfileLevel_HEVC_Main10_AutoLevel : isHEVC ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        let profileStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        if profileStatus != noErr {
            if tenBit {
                VTCompressionSessionInvalidate(session)
                throw CaptureError.encoder(profileStatus)
            }
            NSLog("Cyclop: DeskBeam encoder ignored the profile (\(profileStatus))")
        }

        // The byte cap matters when low-latency rate control was refused:
        // without it the ordinary rate controller chases `Quality` far past
        // the average — measured at over 500 Mbps on fast-changing content.
        // Low-latency mode ignores both `Quality` and the cap: it holds the
        // average as a ceiling, skipping frames rather than exceeding it, so
        // the average is the real limit.
        //
        // Measured on an M5 at 2560x1440, 60 fps, low-latency mode: HEVC at
        // 50 Mbps sends text keyframes at 42.8 dB Y-PSNR and deltas at
        // >= 46.2 dB, against H.264's 40.1 dB and 41.7 dB at 40 Mbps, in
        // ~9.9 ms a frame. 80 Mbps sharpened keyframes to 44.7 dB but really
        // sent 80 Mbps on full-motion content; 50 held at 48.5. HEVC now
        // averages 65 Mbps on a wired link for sharper 1440p text and
        // motion, 40 Mbps over Wi-Fi, where a smaller keyframe means less
        // airtime stalled; the per-second byte cap sits above each (80 and
        // 52 Mbps) so the fallback rate controller is not clamped below the
        // average it is asked for. H.264 stays at 40 Mbps either way.
        let average = isHEVC ? bitrate : 40_000_000
        let byteCap = !isHEVC ? 6_000_000 : bitrate > Self.wirelessBitrate ? 10_000_000 : 6_500_000
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_AverageBitRate: average,
            kVTCompressionPropertyKey_DataRateLimits: [byteCap, 1] as CFArray,
            kVTCompressionPropertyKey_Quality: 0.9,
            // ponytail: same average bitrate at 120 fps, so each frame gets
            // half the bits; raise AverageBitRate if 120 fps text looks soft.
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * 60,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 60.0,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (key, value) in properties {
            // Best effort: an encoder that refuses one still encodes.
            // (Low-latency mode refuses `Quality`, -12900, as expected.)
            let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if status != noErr, key != kVTCompressionPropertyKey_Quality { NSLog("Cyclop: DeskBeam encoder ignored \(key) (\(status))") }
        }
        if isHEVC, let references {
            let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ReferenceBufferCount, value: references as CFNumber)
            if status != noErr { log.error("Encoder ignored the reference limit (\(status, privacy: .public)), a TV may show black") }
        }
        // Long-term references, so a drop under backpressure is repaired
        // by a P frame instead of an IDR (protocol §5.2). Best effort.
        let ltrStatus = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_EnableLTR, value: kCFBooleanTrue)
        if ltrStatus != noErr { log.error("Encoder has no LTR (\(ltrStatus, privacy: .public)), recovering with IDRs") }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return (session, ltrStatus == noErr)
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { return handleAudio(sampleBuffer) }
        guard type == .screen, sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // Idle and blank frames carry a status other than complete.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[.status] as? Int,
           SCFrameStatus(rawValue: raw) != .complete { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        lastPixelBuffer = pixelBuffer
        encode(pixelBuffer, pts: pts)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async {
            guard self.stream === stream else { return }
            self.stream = nil
            self.teardownSession()
            self.onStopped?(error)
        }
    }

    // MARK: - Encoding

    /// On `queue`.
    private func encode(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard let session else { return }
        if lastPTS.isValid, pts <= lastPTS { return }
        lastPTS = pts
        var options: [CFString: Any] = [:]
        let key = forceKey
        var refresh = false
        if key {
            options[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
        } else if recover {
            if let tokens = ltr.withLock({ $0.beginRecovery() }) {
                options[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = tokens.map { NSNumber(value: $0) }
                options[kVTEncodeFrameOptionKey_ForceLTRRefresh] = true
                refresh = true
            } else {
                options[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
            }
        } else if ltrEnabled {
            let acked = ltr.withLock { $0.takeUnreported() }
            if !acked.isEmpty { options[kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = acked.map { NSNumber(value: $0) } }
        }
        let rearmKey = key || (recover && !refresh)
        forceKey = false
        recover = false
        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: options.isEmpty ? nil : options as CFDictionary,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self, status == noErr else { return }
            // No buffer with no error: the rate controller skipped this
            // frame. A skipped IDR or refresh is asked for again, or the
            // viewer would wait on it until the next scheduled keyframe.
            if let sampleBuffer {
                self.emit(sampleBuffer, refresh: refresh)
            } else {
                self.droppedFrames += 1
                if rearmKey || refresh { self.queue.async { if rearmKey { self.forceKey = true } else { self.recover = true } } }
            }
            self.logDiagnosticsIfDue()
        }
    }

    /// From VideoToolbox's callback: every ~30 s, and only when something
    /// happened — a quiet stream logs nothing.
    private func logDiagnosticsIfDue() {
        guard ContinuousClock.now - lastDiagnostics >= .seconds(30) else { return }
        lastDiagnostics = .now
        guard droppedFrames > 0 || keyframes > 0 else { return }
        NSLog("Cyclop: DeskBeam last 30 s: %ld frames dropped by the encoder, %ld keyframes", droppedFrames, keyframes)
        droppedFrames = 0
        keyframes = 0
    }

    private func emit(_ sampleBuffer: CMSampleBuffer, refresh: Bool) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true
        let ltrToken = (attachments?.first?[kVTSampleAttachmentKey_RequireLTRAcknowledgementToken] as? NSNumber)?.intValue

        // Not necessarily contiguous — copied out rather than pointed into.
        var avcc = Data(count: CMBlockBufferGetDataLength(block))
        let copied = avcc.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        guard copied == noErr else { return }

        let isHEVC = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC
        var headerLength: Int32 = 4
        let sets = Self.parameterSets(format, hevc: isHEVC, headerLength: &headerLength)
        guard var annexB = DeskBeamH264.annexB(fromAVCC: avcc, lengthSize: Int(headerLength)) else { return }

        if isKeyframe {
            // Every keyframe, not only on change: the first one can arrive
            // before the session exists, and the server keeps the latest.
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            if isHEVC {
                // By NAL type, not by index: the order is the encoder's to pick.
                func set(_ type: UInt8) -> Data? { sets.first { DeskBeamHEVC.nalType($0) == type } }
                guard let vps = set(DeskBeamHEVC.vpsType), let sps = set(DeskBeamHEVC.spsType), let pps = set(DeskBeamHEVC.ppsType) else { return }
                // An SPS this parser cannot read still decodes: a generic
                // Main string beats a dropped keyframe and a black viewer.
                let codec = DeskBeamHEVC.codecString(fromSPS: sps) ?? (codecType == "hevc10" ? "hvc1.2.4.L150.90" : "hvc1.1.6.L150.90")
                // By the SPS, not by what was asked: profile 2 is Main 10.
                onConfig?(codec, codec.hasPrefix("hvc1.2.") ? "hevc10" : "hevc", Int(dimensions.width), Int(dimensions.height), fps)
                annexB = DeskBeamHEVC.prependingParameterSets(vps: vps, sps: sps, pps: pps, to: annexB)
            } else {
                guard sets.count >= 2, let codec = DeskBeamH264.codecString(fromSPS: sets[0]) else { return }
                onConfig?(codec, "h264", Int(dimensions.width), Int(dimensions.height), fps)
                annexB = DeskBeamH264.prependingParameterSets(sps: sets[0], pps: sets[1], to: annexB)
            }
        }

        let header = DeskBeamFrameHeader(
            flags: isKeyframe ? DeskBeamFrameHeader.keyframeFlag : 0,
            timestampUs: microseconds(since: CMSampleBufferGetPresentationTimeStamp(sampleBuffer)),
            seq: seq
        )
        ltr.withLock { tracker in
            // An IDR leaves nothing earlier to reference; the refresh ends
            // the stretch whose LTRs the server dropped.
            if isKeyframe { tracker.reset() }
            if isKeyframe || refresh { tracker.recoveryEmitted() }
            if let ltrToken { tracker.record(token: ltrToken, seq: seq) }
        }
        seq &+= 1
        if isKeyframe { keyframes += 1 }
        onFrame?(header.encoded() + annexB, isKeyframe, refresh && !isKeyframe)
    }

    private func microseconds(since pts: CMTime) -> UInt64 {
        let elapsed = CMTimeGetSeconds(CMTimeSubtract(pts, origin))
        return elapsed.isFinite ? UInt64(max(0, elapsed) * 1_000_000) : 0
    }

    // MARK: - Audio

    /// On `audioQueue`. Float32 from ScreenCaptureKit, planar or not, to
    /// interleaved Int16LE stereo with the audio header in front.
    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        guard audioEnabled.withLock({ $0 }), let onAudio, sampleBuffer.isValid,
              let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, asbd.mBitsPerChannel == 32,
              asbd.mSampleRate > 0, asbd.mSampleRate <= Double(UInt16.max)
        else { return }
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let pcm: Data? = try? sampleBuffer.withAudioBufferList { list, _ -> Data? in
            var channels: [DeskBeamPCM.Channel] = []
            var frames = Int.max
            for buffer in list {
                guard let base = buffer.mData?.assumingMemoryBound(to: Float.self) else { return nil }
                let count = planar ? 1 : max(Int(buffer.mNumberChannels), 1)
                frames = min(frames, Int(buffer.mDataByteSize) / (4 * count))
                for c in 0..<count { channels.append((UnsafePointer(base + c), count)) }
            }
            guard frames != .max else { return nil }
            return DeskBeamPCM.int16Interleaved(channels, frames: frames, outputChannels: Self.channelCount)
        }
        guard let pcm, !pcm.isEmpty else { return }
        let header = DeskBeamAudioHeader(
            timestampUs: microseconds(since: CMSampleBufferGetPresentationTimeStamp(sampleBuffer)),
            sampleRate: UInt16(asbd.mSampleRate),
            channels: UInt8(Self.channelCount)
        )
        onAudio(header.encoded() + pcm)
    }

    /// Every parameter set in the format: SPS, PPS for H.264; VPS, SPS,
    /// PPS (in whatever order the encoder chose) for HEVC.
    private static func parameterSets(_ format: CMFormatDescription, hevc: Bool, headerLength: inout Int32) -> [Data] {
        let get = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
        var count = 0
        guard get(format, 0, nil, nil, &count, &headerLength) == noErr else { return [] }
        return (0..<count).compactMap { index in
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            guard get(format, index, &pointer, &size, nil, nil) == noErr, let pointer else { return nil }
            return Data(bytes: pointer, count: size)
        }
    }
}
