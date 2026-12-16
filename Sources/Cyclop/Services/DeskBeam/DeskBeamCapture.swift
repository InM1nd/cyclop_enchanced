import CoreMedia
import CyclopLogic
import Foundation
import os
import ScreenCaptureKit
import VideoToolbox

/// One display in, header-prefixed H.264 Annex B access units out — and,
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

    /// The codec string and size to announce before the next keyframe.
    var onConfig: ((_ codec: String, _ width: Int, _ height: Int) -> Void)?
    /// A complete frame: 13-byte header, then Annex B.
    var onFrame: ((_ frame: Data, _ isKeyframe: Bool) -> Void)?
    /// A complete audio packet: 13-byte header, then interleaved Int16LE.
    var onAudio: ((_ packet: Data) -> Void)?
    /// The system stopped the stream on its own (display gone, permission pulled).
    var onStopped: ((Error) -> Void)?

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

    // Touched only from VideoToolbox's output callbacks, which are serial.
    private var seq: UInt32 = 0

    /// `waitForDisplay`: the display was only just created — a virtual one
    /// — and ScreenCaptureKit lists it a moment later than CoreGraphics.
    func start(display displayID: CGDirectDisplayID, targetSize: (width: Int, height: Int), audio: Bool, waitForDisplay: Bool = false) async throws {
        await stop()
        var display: SCDisplay?
        let deadline = Date().addingTimeInterval(waitForDisplay ? 3 : 0)
        repeat {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            display = content.displays.first(where: { $0.displayID == displayID })
            if display == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
        } while display == nil && Date() < deadline
        guard let display else { throw CaptureError.displayNotFound }

        let config = SCStreamConfiguration()
        config.width = targetSize.width
        config.height = targetSize.height
        // Retina pixels, scaled down by ScreenCaptureKit when the PC is
        // smaller, rather than point-sized pixels scaled up.
        config.captureResolution = .best
        config.scalesToFit = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // Matches the 709 tags the encoder writes into the stream.
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.sRGB
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = true
        config.queueDepth = 6
        config.capturesAudio = audio
        config.sampleRate = Self.sampleRate
        config.channelCount = Self.channelCount
        // Cyclop's own sounds stay on the Mac.
        config.excludesCurrentProcessAudio = true
        audioEnabled.withLock { $0 = audio }

        try queue.sync {
            origin = CMClockGetTime(CMClockGetHostTimeClock())
            seq = 0
            forceKey = true
            lastPixelBuffer = nil
            lastPTS = .invalid
            session = try Self.makeSession(width: targetSize.width, height: targetSize.height)
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        // Always attached: audio switched on mid-stream only flips the config.
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        do {
            try await stream.startCapture()
        } catch {
            queue.sync { teardownSession() }
            throw error
        }
        queue.sync {
            self.stream = stream
            self.config = config
        }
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

    /// Next frame is an IDR — now, from the last picture, if the screen is still.
    func forceKeyframe() {
        queue.async {
            self.forceKey = true
            if let buffer = self.lastPixelBuffer {
                let now = CMClockGetTime(CMClockGetHostTimeClock())
                self.encode(buffer, pts: self.lastPTS.isValid && now <= self.lastPTS ? CMTimeAdd(self.lastPTS, CMTime(value: 1, timescale: 600)) : now)
            }
        }
    }

    private func teardownSession() {
        if let session {
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        lastPixelBuffer = nil
    }

    private static func makeSession(width: Int, height: Int) throws -> VTCompressionSession {
        func create(_ spec: [CFString: Any]) -> (OSStatus, VTCompressionSession?) {
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil,
                width: Int32(width),
                height: Int32(height),
                codecType: kCMVideoCodecType_H264,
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

        // 40 Mbps keeps small text sharp over a LAN. The byte cap matters
        // when low-latency rate control was refused: without it the
        // ordinary rate controller chases `Quality` far past the average —
        // measured at over 500 Mbps on fast-changing content. Low-latency
        // mode holds the average on its own and ignores `Quality`.
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: 40_000_000,
            kVTCompressionPropertyKey_DataRateLimits: [6_000_000, 1] as CFArray,
            kVTCompressionPropertyKey_Quality: 0.9,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 3600,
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
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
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
        let properties: CFDictionary? = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        forceKey = false
        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: properties,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer, let self else { return }
            self.emit(sampleBuffer)
        }
    }

    private func emit(_ sampleBuffer: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer),
              let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = (attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) != true

        // Not necessarily contiguous — copied out rather than pointed into.
        var avcc = Data(count: CMBlockBufferGetDataLength(block))
        let copied = avcc.withUnsafeMutableBytes { bytes in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        guard copied == noErr else { return }

        var headerLength: Int32 = 4
        let sps = Self.parameterSet(format, index: 0, headerLength: &headerLength)
        let pps = Self.parameterSet(format, index: 1, headerLength: &headerLength)
        guard var annexB = DeskBeamH264.annexB(fromAVCC: avcc, lengthSize: Int(headerLength)) else { return }

        if isKeyframe {
            guard let sps, let pps, let codec = DeskBeamH264.codecString(fromSPS: sps) else { return }
            // Every keyframe, not only on change: the first one can arrive
            // before the session exists, and the server keeps the latest.
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            onConfig?(codec, Int(dimensions.width), Int(dimensions.height))
            annexB = DeskBeamH264.prependingParameterSets(sps: sps, pps: pps, to: annexB)
        }

        let header = DeskBeamFrameHeader(
            flags: isKeyframe ? DeskBeamFrameHeader.keyframeFlag : 0,
            timestampUs: microseconds(since: CMSampleBufferGetPresentationTimeStamp(sampleBuffer)),
            seq: seq
        )
        seq &+= 1
        onFrame?(header.encoded() + annexB, isKeyframe)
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

    private static func parameterSet(_ format: CMFormatDescription, index: Int, headerLength: inout Int32) -> Data? {
        var pointer: UnsafePointer<UInt8>?
        var size = 0
        let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format,
            parameterSetIndex: index,
            parameterSetPointerOut: &pointer,
            parameterSetSizeOut: &size,
            parameterSetCountOut: nil,
            nalUnitHeaderLengthOut: &headerLength
        )
        guard status == noErr, let pointer else { return nil }
        return Data(bytes: pointer, count: size)
    }
}
