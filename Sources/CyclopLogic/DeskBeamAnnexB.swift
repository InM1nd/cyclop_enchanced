import Foundation

/// The PC's picture on its way into VideoToolbox: Annex B (start codes) in,
/// parameter sets and length-prefixed NAL units out — the reverse of what
/// `DeskBeamH264.annexB` does for the Mac's own screen.
public enum DeskBeamAnnexB {
    /// Byte ranges of the NAL units, start codes and zero padding left out.
    public static func units(in data: Data) -> [Range<Int>] {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            let count = bytes.count
            var units: [Range<Int>] = []
            var start: Int?
            func close(at end: Int) {
                guard let begin = start else { return }
                // A NAL never ends in zero: these belong to the next start code.
                var last = end
                while last > begin, bytes[last - 1] == 0 { last -= 1 }
                if last > begin { units.append(begin..<last) }
            }
            var i = 0
            while i + 2 < count {
                // The third byte decides how far to jump, so most of the
                // picture is looked at once every three bytes.
                if bytes[i + 2] > 1 {
                    i += 3
                } else if bytes[i] == 0, bytes[i + 1] == 0, bytes[i + 2] == 1 {
                    close(at: i)
                    start = i + 3
                    i += 3
                } else {
                    i += 1
                }
            }
            close(at: count)
            return units
        }
    }

    public struct AccessUnit {
        /// SPS, PPS — with VPS in front for HEVC. Empty when the unit has none.
        public var parameterSets: [Data] = []
        /// Everything else, each NAL behind its 4-byte big-endian length.
        public var sample = Data()
    }

    public static func parse(_ data: Data, hevc: Bool) -> AccessUnit {
        let data = data.startIndex == 0 ? data : Data(data)
        var unit = AccessUnit()
        unit.sample.reserveCapacity(data.count + 16)
        var sets: [UInt8: Data] = [:]
        for range in units(in: data) {
            let first = data[range.lowerBound]
            let type = hevc ? (first >> 1) & 0x3F : first & 0x1F
            switch (hevc, type) {
            case (true, 32...34), (false, 7), (false, 8):
                if sets[type] == nil { sets[type] = Data(data[range]) }
            case (true, 35), (false, 9):
                break // access unit delimiter: nothing for a length-prefixed stream
            default:
                withUnsafeBytes(of: UInt32(range.count).bigEndian) { unit.sample.append(contentsOf: $0) }
                unit.sample.append(data[range])
            }
        }
        let order: [UInt8] = hevc ? [32, 33, 34] : [7, 8]
        let found = order.compactMap { sets[$0] }
        if found.count == order.count { unit.parameterSets = found }
        return unit
    }
}
