import AppKit
import CyclopLogic

/// The Mac pointer's shape for the PC (protocol §5.1), which draws its own
/// pointer while it controls the Mac — so a text field shows an I-beam
/// there too, not a stuck arrow.
///
/// Polled, not observed: no notification says the system cursor changed.
/// Runs only between `start` and `stop`, which the store ties to
/// streaming with control on; otherwise no timer exists at all.
@MainActor
final class DeskBeamCursor {
    /// ~30 Hz: a shape change lands within a frame or two of the picture.
    private static let interval: TimeInterval = 1.0 / 30

    private var timer: Timer?
    /// Last image and hotspot seen, to skip redrawing an unchanged cursor.
    private var lastImage: NSImage?
    private var lastHotSpot = NSPoint(x: -1, y: -1)
    private var lastHash: String?
    private let send: (_ hash: String, _ width: Int, _ height: Int, _ hotX: Int, _ hotY: Int, _ rgba: Data) -> Void

    init(send: @escaping (_ hash: String, _ width: Int, _ height: Int, _ hotX: Int, _ hotY: Int, _ rgba: Data) -> Void) {
        self.send = send
    }

    /// From scratch: a new session's server has no shape yet.
    func start() {
        guard timer == nil else { return }
        lastImage = nil
        lastHash = nil
        poll()
        let timer = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = Self.interval / 4
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        lastImage = nil
    }

    private func poll() {
        // ponytail: the system cursor is fetched and redrawn every tick when
        // it comes back as a new object; cache on a cheaper key if it shows up.
        let cursor = NSCursor.currentSystem ?? NSCursor.current
        let image = cursor.image
        let hotSpot = cursor.hotSpot
        // Same object, same hotspot: same shape, nothing to draw.
        if image === lastImage, hotSpot == lastHotSpot { return }
        lastImage = image
        lastHotSpot = hotSpot
        guard let bitmap = Self.render(image, hotSpot: hotSpot) else { return }
        let hash = DeskBeamCursorBitmap.hash(width: bitmap.width, height: bitmap.height, hotX: bitmap.hotX, hotY: bitmap.hotY, rgba: bitmap.rgba)
        guard hash != lastHash else { return }
        lastHash = hash
        send(hash, bitmap.width, bitmap.height, bitmap.hotX, bitmap.hotY, Data(bitmap.rgba))
    }

    /// Straight RGBA, at most 64 pixels a side; the hotspot (points,
    /// top-left origin) scaled to the bitmap's pixels.
    private static func render(_ image: NSImage, hotSpot: NSPoint) -> (width: Int, height: Int, hotX: Int, hotY: Int, rgba: [UInt8])? {
        guard let layout = DeskBeamCursorBitmap.layout(
            width: image.size.width, height: image.size.height, hotX: hotSpot.x, hotY: hotSpot.y
        ) else { return nil }
        let w = layout.width, h = layout.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        // Core Graphics only draws premultiplied; straightened below.
        let drawn = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            // Picks the image's best representation for this pixel size.
            image.draw(in: NSRect(x: 0, y: 0, width: w, height: h), from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
        guard drawn else { return nil }
        DeskBeamCursorBitmap.unpremultiply(&rgba)
        return (w, h, layout.hotX, layout.hotY, rgba)
    }
}
