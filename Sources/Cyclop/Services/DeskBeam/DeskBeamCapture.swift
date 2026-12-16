import CoreMedia
import CyclopLogic
import Foundation
import ScreenCaptureKit
import VideoToolbox

/// One display in, header-prefixed H.264 Annex B access units out.
///
/// ScreenCaptureKit hands frames to `queue`, they are encoded there, and
/// VideoToolbox calls back with the compressed units on its own thread. Capture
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
    /// The system stopped the stream on its own (display gone, permission pulled).
    var onStopped: ((Error) -> Void)?

    private let queue = DispatchQueue(label: "com.cyclop.deskbeam.capture", qos: .userInteractive)
    private var stream: SCStream?
    private var session: VTCompressionSession?
    /// The last captured picture. ScreenCaptureKit sends nothing while the
    /// screen is still, so a viewer that joins then would wait on a keyframe
    /// until the mouse moved — this gets re-encoded instead.
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS = CMTime.invalid
    private var forceKey = true

    // Touched only from VideoToolbox's output callbacks, which are serial.
    private var firstPTS: CMTime?
    private var seq: UInt32 = 0

    func start(display displayID: CGDirectDisplayID, targetSize: (width: Int, height: Int)) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw CaptureError.displayNotFound
        }

        let config = SCStreamConfiguration()
        config.width = targetSize.width
        config.height = targetSize.height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.showsCursor = true
        config.queueDepth = 4

        try queue.sync {
            firstPTS = nil
            seq = 0
            forceKey = true
            lastPixelBuffer = nil
            lastPTS = .invalid
            session = try Self.makeSession(width: targetSize.width, height: targetSize.height)
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        do {
            try await stream.startCapture()
        } catch {
            queue.sync { teardownSession() }
            throw error
        }
        queue.sync { self.stream = stream }
    }

    func stop() async {
        let stream = queue.sync { () -> SCStream? in
            let stream = self.stream
            self.stream = nil
            return stream
        }
        if let stream {
            try? await stream.stopCapture()
            try? stream.removeStreamOutput(self, type: .screen)
        }
        queue.sync { teardownSession() }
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

        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: 25_000_000,
            kVTCompressionPropertyKey_ExpectedFrameRate: 60,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 300,
        ]
        for (key, value) in properties {
            // Best effort: an encoder that refuses one still encodes.
            let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
            if status != noErr { NSLog("Cyclop: DeskBeam encoder ignored \(key) (\(status))") }
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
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

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let start = firstPTS ?? pts
        firstPTS = start
        let elapsed = CMTimeGetSeconds(CMTimeSubtract(pts, start))
        let header = DeskBeamFrameHeader(
            flags: isKeyframe ? DeskBeamFrameHeader.keyframeFlag : 0,
            timestampUs: UInt64(max(0, elapsed) * 1_000_000),
            seq: seq
        )
        seq &+= 1
        onFrame?(header.encoded() + annexB, isKeyframe)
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
