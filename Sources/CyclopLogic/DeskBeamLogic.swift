import CryptoKit
import Foundation

/// The parts of DeskBeam (Mac → Windows screen sharing, wire protocol v2) that
/// can be checked without a screen, a socket or an encoder.

public enum DeskBeamGeometry {
    /// Largest size with the source's aspect that fits inside the max box,
    /// never larger than the source itself, rounded down to even numbers —
    /// 4:2:0 chroma is subsampled by two in both directions, so H.264 wants
    /// even dimensions.
    public static func fitSize(sourceWidth: Int, sourceHeight: Int, maxWidth: Int, maxHeight: Int) -> (width: Int, height: Int) {
        guard sourceWidth > 0, sourceHeight > 0 else { return (2, 2) }
        let boxW = max(maxWidth, 2)
        let boxH = max(maxHeight, 2)
        // Integer math: a float scale turns 1964 × (1440 / 1964) into 1439.
        var w = sourceWidth, h = sourceHeight
        if w > boxW || h > boxH {
            if w * boxH > boxW * h {
                h = h * boxW / w
                w = boxW
            } else {
                w = w * boxH / h
                h = boxH
            }
        }
        return (max(2, w & ~1), max(2, h & ~1))
    }
    /// Whether two screens differ in shape by more than 1% — a 1366x768
    /// laptop is 16:9 for this, a 3024x1964 MacBook is not. Unknown sizes
    /// (zero) never differ: nothing to match.
    public static func aspectDiffers(width: Int, height: Int, otherWidth: Int, otherHeight: Int) -> Bool {
        guard width > 0, height > 0, otherWidth > 0, otherHeight > 0 else { return false }
        let a = width * otherHeight, b = otherWidth * height
        return abs(a - b) * 100 > max(a, b)
    }
}

/// The 13 bytes in front of every binary video message.
public struct DeskBeamFrameHeader: Equatable {
    public static let size = 13
    public static let keyframeFlag: UInt8 = 0x01

    public var flags: UInt8
    public var timestampUs: UInt64
    public var seq: UInt32

    public init(flags: UInt8, timestampUs: UInt64, seq: UInt32) {
        self.flags = flags
        self.timestampUs = timestampUs
        self.seq = seq
    }

    public var isKeyframe: Bool { flags & Self.keyframeFlag != 0 }

    /// Big-endian, field after field: flags, timestamp, sequence.
    public func encoded() -> Data {
        var data = Data(capacity: Self.size)
        data.append(flags)
        withUnsafeBytes(of: timestampUs.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: seq.bigEndian) { data.append(contentsOf: $0) }
        return data
    }

    public init?(data: Data) {
        guard data.count >= Self.size else { return nil }
        let bytes = [UInt8](data.prefix(Self.size))
        flags = bytes[0]
        timestampUs = bytes[1...8].reduce(0) { $0 << 8 | UInt64($1) }
        seq = bytes[9...12].reduce(0) { $0 << 8 | UInt32($1) }
    }
}

/// The 13 bytes in front of every binary audio message. The top bit of the
/// first byte is what tells it from a video frame.
public struct DeskBeamAudioHeader: Equatable {
    public static let size = 13
    public static let marker: UInt8 = 0x80
    /// Signed 16-bit little-endian, interleaved.
    public static let formatInt16LE: UInt8 = 1

    public var timestampUs: UInt64
    public var sampleRate: UInt16
    public var channels: UInt8
    public var format: UInt8

    public init(timestampUs: UInt64, sampleRate: UInt16 = 48000, channels: UInt8 = 2, format: UInt8 = Self.formatInt16LE) {
        self.timestampUs = timestampUs
        self.sampleRate = sampleRate
        self.channels = channels
        self.format = format
    }

    /// Big-endian: marker, timestamp, rate, channels, format.
    public func encoded() -> Data {
        var data = Data(capacity: Self.size)
        data.append(Self.marker)
        withUnsafeBytes(of: timestampUs.bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: sampleRate.bigEndian) { data.append(contentsOf: $0) }
        data.append(channels)
        data.append(format)
        return data
    }

    public init?(data: Data) {
        guard data.count >= Self.size else { return nil }
        let bytes = [UInt8](data.prefix(Self.size))
        guard bytes[0] == Self.marker else { return nil }
        timestampUs = bytes[1...8].reduce(0) { $0 << 8 | UInt64($1) }
        sampleRate = UInt16(bytes[9]) << 8 | UInt16(bytes[10])
        channels = bytes[11]
        format = bytes[12]
    }
}

public enum DeskBeamPCM {
    /// One source channel: where its first sample is, and how many floats
    /// apart its samples are — 1 for planar audio, the channel count for
    /// interleaved.
    public typealias Channel = (samples: UnsafePointer<Float>, stride: Int)

    /// Float32 in [-1, 1] to interleaved Int16LE with `outputChannels`
    /// channels. Out-of-range samples clip; a mono source is copied to
    /// every output channel; NaN is silence.
    public static func int16Interleaved(_ channels: [Channel], frames: Int, outputChannels: Int = 2) -> Data {
        guard !channels.isEmpty, frames > 0, outputChannels > 0 else { return Data() }
        var out = Data(count: frames * outputChannels * 2)
        out.withUnsafeMutableBytes { raw in
            let dest = raw.bindMemory(to: Int16.self)
            for c in 0..<outputChannels {
                let source = channels[min(c, channels.count - 1)]
                for f in 0..<frames {
                    let sample = source.samples[f * source.stride]
                    let clipped = sample.isNaN ? 0 : min(max(sample, -1), 1)
                    dest[f * outputChannels + c] = Int16((clipped * 32767).rounded()).littleEndian
                }
            }
        }
        return out
    }
}

public enum DeskBeamH264 {
    public static let startCode: [UInt8] = [0, 0, 0, 1]

    /// Length-prefixed NAL units (what VideoToolbox hands out) to start-code
    /// separated ones (what the browser decoder takes). Nil on a length that
    /// runs past the end — a truncated buffer is not worth half-sending.
    public static func annexB(fromAVCC avcc: Data, lengthSize: Int = 4) -> Data? {
        guard (1...4).contains(lengthSize) else { return nil }
        let bytes = [UInt8](avcc)
        var out = Data(capacity: bytes.count + 16)
        var index = 0
        while index < bytes.count {
            guard index + lengthSize <= bytes.count else { return nil }
            var length = 0
            for byte in bytes[index..<index + lengthSize] { length = length << 8 | Int(byte) }
            index += lengthSize
            guard length > 0, index + length <= bytes.count else { return nil }
            out.append(contentsOf: startCode)
            out.append(contentsOf: bytes[index..<index + length])
            index += length
        }
        return out
    }

    /// SPS and PPS in front of an access unit, so a keyframe decodes on its own.
    public static func prependingParameterSets(sps: Data, pps: Data, to annexB: Data) -> Data {
        var out = Data(capacity: sps.count + pps.count + annexB.count + 8)
        out.append(contentsOf: startCode)
        out.append(sps)
        out.append(contentsOf: startCode)
        out.append(pps)
        out.append(annexB)
        return out
    }

    /// `avc1.PPCCLL` — profile, constraint flags and level, straight from
    /// the SPS bytes after the NAL header.
    public static func codecString(fromSPS sps: Data) -> String? {
        let bytes = [UInt8](sps)
        guard bytes.count >= 4 else { return nil }
        return String(format: "avc1.%02x%02x%02x", bytes[1], bytes[2], bytes[3])
    }
}

public enum DeskBeamHEVC {
    /// HEVC NAL unit types: `(firstByte >> 1) & 0x3F`.
    public static let vpsType: UInt8 = 32, spsType: UInt8 = 33, ppsType: UInt8 = 34

    public static func nalType(_ nal: Data) -> UInt8? {
        nal.first.map { ($0 >> 1) & 0x3F }
    }

    /// VPS, SPS and PPS in front of an access unit, so an IDR decodes on its own.
    public static func prependingParameterSets(vps: Data, sps: Data, pps: Data, to annexB: Data) -> Data {
        var out = Data(capacity: vps.count + sps.count + pps.count + annexB.count + 12)
        for set in [vps, sps, pps] {
            out.append(contentsOf: DeskBeamH264.startCode)
            out.append(set)
        }
        out.append(annexB)
        return out
    }

    /// `hvc1.P.C.TL.B…` (ISO/IEC 14496-15, E.3) from the SPS's
    /// profile_tier_level: profile space and idc, the compatibility flags
    /// bit-reversed in hex, tier and level, then the constraint bytes with
    /// trailing zero bytes dropped. Emulation-prevention bytes are stripped
    /// first — Main's `60 00 00 00` flags always carry one.
    public static func codecString(fromSPS sps: Data) -> String? {
        // Two-byte NAL header, then the RBSP.
        var rbsp: [UInt8] = []
        var zeros = 0
        for byte in sps.dropFirst(2) {
            if zeros >= 2, byte == 3 { zeros = 0; continue }
            zeros = byte == 0 ? zeros + 1 : 0
            rbsp.append(byte)
            if rbsp.count == 13 { break }
        }
        // [0] vps id / sub layers, [1] space-tier-profile, [2..5] compat,
        // [6..11] constraints, [12] level.
        guard rbsp.count == 13 else { return nil }
        let space = ["", "A", "B", "C"][Int(rbsp[1] >> 6)]
        let tier = rbsp[1] & 0x20 != 0 ? "H" : "L"
        let profile = rbsp[1] & 0x1F
        let compat = rbsp[2...5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var reversed: UInt32 = 0
        for bit in 0..<32 where compat & (1 << bit) != 0 { reversed |= 1 << (31 - bit) }
        var constraints = Array(rbsp[6...11])
        while constraints.last == 0 { constraints.removeLast() }
        let parts = ["hvc1", "\(space)\(profile)", String(reversed, radix: 16, uppercase: true), "\(tier)\(rbsp[12])"]
            + constraints.map { String(format: "%02X", $0) }
        return parts.joined(separator: ".")
    }
}

public enum DeskBeamAuth {
    /// HMAC-SHA256(key: UTF-8 secret, message: UTF-8 nonce) as lowercase hex.
    public static func hmacHex(secret: String, message: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(secret.utf8)))
        return hex(Data(mac))
    }

    /// Same answer for every mismatch, however early it happens.
    public static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    public static func verify(hmac: String, secret: String, nonce: String) -> Bool {
        constantTimeEquals(hmac.lowercased(), hmacHex(secret: secret, message: nonce))
    }

    /// Six digits, leading zeros kept.
    public static func pairingCode() -> String {
        String(format: "%06d", Int.random(in: 0..<1_000_000))
    }

    public static func randomHex(bytes count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return hex(Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

/// Cursor shape sync (protocol §5.1): the pointer as straight RGBA, keyed
/// by a hash so the PC gets each bitmap once per viewer.
public enum DeskBeamCursorBitmap {
    /// Largest edge the protocol allows.
    public static let maxSide = 64

    /// Premultiplied RGBA (what Core Graphics draws) to straight RGBA, in
    /// place. Fully transparent pixels become all zero.
    public static func unpremultiply(_ rgba: inout [UInt8]) {
        for i in stride(from: 0, to: rgba.count - 3, by: 4) {
            let a = Int(rgba[i + 3])
            if a == 0 {
                rgba[i] = 0; rgba[i + 1] = 0; rgba[i + 2] = 0
            } else if a < 255 {
                for c in 0..<3 { rgba[i + c] = UInt8(min(255, (Int(rgba[i + c]) * 255 + a / 2) / a)) }
            }
        }
    }

    /// Pixel size and hotspot for a `width`×`height` point image: 2x when it
    /// still fits in 64, else scaled down to fit, aspect kept; the hotspot
    /// scaled the same way and clamped onto the bitmap.
    public static func layout(width: Double, height: Double, hotX: Double, hotY: Double)
        -> (width: Int, height: Int, hotX: Int, hotY: Int, scale: Double)?
    {
        guard width > 0, height > 0, width.isFinite, height.isFinite else { return nil }
        let scale = min(2, Double(maxSide) / max(width, height))
        let w = max(1, min(maxSide, Int((width * scale).rounded())))
        let h = max(1, min(maxSide, Int((height * scale).rounded())))
        func clamp(_ v: Double, _ upper: Int) -> Int {
            v.isFinite ? min(max(Int((v * scale).rounded(.down)), 0), upper - 1) : 0
        }
        return (w, h, clamp(hotX, w), clamp(hotY, h), scale)
    }

    /// FNV-1a 64 over width, height, hotX, hotY (each UInt16 big-endian),
    /// then the RGBA bytes — as 16 lowercase hex characters.
    public static func hash(width: Int, height: Int, hotX: Int, hotY: Int, rgba: [UInt8]) -> String {
        var h = fnv1aOffset
        for v in [width, height, hotX, hotY] {
            let u = UInt16(truncatingIfNeeded: v)
            h = fnv1a(h, UInt8(u >> 8)); h = fnv1a(h, UInt8(u & 0xFF))
        }
        for b in rgba { h = fnv1a(h, b) }
        return hex64(h)
    }

    public static let fnv1aOffset: UInt64 = 0xcbf2_9ce4_8422_2325

    @inline(__always) public static func fnv1a(_ h: UInt64, _ byte: UInt8) -> UInt64 {
        (h ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
    }

    public static func hex64(_ v: UInt64) -> String {
        let s = String(v, radix: 16)
        return String(repeating: "0", count: 16 - s.count) + s
    }
}

/// VideoToolbox long-term reference bookkeeping (protocol §5.2). The
/// encoder picks which frames are LTRs and hands back a token for each;
/// the viewer acknowledges the highest `seq` it decoded. After frames were
/// dropped, a P frame off an acknowledged LTR repairs the picture instead
/// of a full IDR.
///
/// ponytail: plain `<=` on `seq`, which wraps after ~414 days at 120 fps.
public struct DeskBeamLTRTracker {
    /// Unacknowledged LTRs kept. Once acks flow, VideoToolbox tags nearly
    /// every frame (measured on an M5), and an ack trails by ~150 ms plus
    /// the round trip: 256 frames is two seconds at 120 fps.
    public static let maxPending = 256
    /// Acknowledged LTRs kept; the encoder only needs the newest few.
    public static let maxTokens = 8

    public private(set) var pending: [(token: Int, seq: UInt32)] = []
    /// Oldest first.
    public private(set) var acknowledged: [Int] = []
    public private(set) var lastAcknowledgedSeq: UInt32?
    private var unreported: [Int] = []
    /// Between a recovery request and its refresh frame: frames still coming
    /// out of the encoder are dropped by the server, so their LTRs must not
    /// count as acknowledged later.
    private var discarding = false

    public init() {}

    /// IDR or new viewer: nothing before it can be referenced any more.
    public mutating func reset() {
        pending.removeAll()
        acknowledged.removeAll()
        unreported.removeAll()
        lastAcknowledgedSeq = nil
        discarding = false
    }

    /// An output frame carried an LTR token.
    public mutating func record(token: Int, seq: UInt32) {
        guard !discarding else { return }
        pending.append((token, seq))
        if pending.count > Self.maxPending { pending.removeFirst(pending.count - Self.maxPending) }
    }

    /// The viewer decoded everything up to `seq`. Only the newest LTR it
    /// covers is acknowledged — the freshest picture to refresh from.
    public mutating func acknowledge(seq: UInt32) {
        if let last = lastAcknowledgedSeq, seq <= last { return }
        lastAcknowledgedSeq = seq
        guard let newest = pending.last(where: { $0.seq <= seq })?.token else { return }
        pending.removeAll { $0.seq <= seq }
        acknowledged.append(newest)
        unreported.append(newest)
        if acknowledged.count > Self.maxTokens { acknowledged.removeFirst(acknowledged.count - Self.maxTokens) }
    }

    /// Newly acknowledged tokens for the encoder, once each.
    public mutating func takeUnreported() -> [Int] {
        defer { unreported.removeAll() }
        return unreported
    }

    /// Tokens to refresh from, or nil when an IDR is the only way back.
    /// Unacknowledged LTRs are forgotten: they may be among the dropped.
    public mutating func beginRecovery() -> [Int]? {
        pending.removeAll()
        unreported.removeAll()
        discarding = true
        return acknowledged.isEmpty ? nil : acknowledged
    }

    /// The refresh (or an IDR) came out: LTRs count again from here.
    public mutating func recoveryEmitted() {
        discarding = false
    }
}
