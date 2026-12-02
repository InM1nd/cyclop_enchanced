import Foundation

/// One quiet heads-up when the disk runs low, not a nag: it fires once on
/// crossing below the threshold and re-arms only after free space climbs
/// back past it with some margin, so hovering at the line stays silent.
public enum LowDiskSpace {
    /// The larger of 10 GB and 5% of the volume.
    public static func threshold(capacity: Int64) -> Int64 {
        max(10_000_000_000, capacity / 20)
    }

    /// Returns whether to notify now, and whether a notice is outstanding.
    public static func check(free: Int64, capacity: Int64, notified: Bool) -> (notify: Bool, notified: Bool) {
        let line = threshold(capacity: capacity)
        if free < line { return (!notified, true) }
        if free > line + line / 5 { return (false, false) }
        return (false, notified)
    }
}
