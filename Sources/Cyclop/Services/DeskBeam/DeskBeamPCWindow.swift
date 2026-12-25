import AppKit
import AVFoundation
import Carbon.HIToolbox
import CyclopLogic

/// The PC in a window: its picture, this Mac's mouse and keyboard going
/// back, and in the title bar which monitor and whether it is heard.
///
/// One per session. Closing it ends the session; a session that ends by
/// itself leaves it open with the reason, for the user to read and close.
@MainActor
final class DeskBeamPCWindow: NSObject, NSWindowDelegate {
    /// Protocol §6.2 messages for the PC.
    var onSend: (([String: Any]) -> Void)?
    var onClose: (() -> Void)?
    var onAudio: ((Bool) -> Void)?

    private let window: NSWindow
    private let view: DeskBeamPCView
    private let monitors = NSPopUpButton(frame: .zero, pullsDown: false)
    private let audioButton = NSButton()
    private var audioOn: Bool
    private var config: DeskBeamServer.PCConfig?
    private var keyMonitor: Any?

    init(name: String, video: AVSampleBufferDisplayLayer, audio: Bool) {
        view = DeskBeamPCView(video: video)
        audioOn = audio
        // Sized like a common PC monitor until the PC says otherwise.
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1120, height: 630),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false
        )
        super.init()
        window.title = name
        window.contentView = view
        window.contentMinSize = NSSize(width: 480, height: 270)
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenPrimary]
        window.isReleasedWhenClosed = false
        window.delegate = self
        view.onSend = { [weak self] in self?.onSend?($0) }
        addTitleBarControls()
        view.message = localized("Connecting to %@…", name)
    }

    func show() {
        // An accessory app has no Dock icon and no place in ⌘Tab; a window
        // worked in for a while needs both.
        NSApp.setActivationPolicy(.regular)
        fit(NSSize(width: 16, height: 9))
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        installKeyMonitor()
        // A turn later: asked for in the same one, activation is refused to
        // what the system still takes for an accessory app.
        DispatchQueue.main.async { [window] in
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    func close() {
        window.close()
    }

    func apply(_ config: DeskBeamServer.PCConfig) {
        let old = self.config
        self.config = config
        view.pixelSize = NSSize(width: config.width, height: config.height)
        view.message = nil
        if old?.width != config.width || old?.height != config.height { fit(view.pixelSize) }
        monitors.isHidden = config.monitors.count < 2
        monitors.removeAllItems()
        for monitor in config.monitors {
            monitors.addItem(withTitle: "")
            // Titled apart: `addItem(withTitle:)` drops an item of the same
            // name, and two equal monitors are common.
            monitors.lastItem?.title = monitor.name
            monitors.lastItem?.representedObject = monitor.id
        }
        if let index = config.monitors.firstIndex(where: { $0.id == config.monitor }) { monitors.selectItem(at: index) }
    }

    func applyCursor(_ message: [String: Any]) {
        view.applyCursor(message)
    }

    /// The session is over; the last picture stays under the reason.
    func end(_ reason: String) {
        view.message = reason
        view.isLive = false
        removeKeyMonitor()
        monitors.isEnabled = false
        audioButton.isEnabled = false
    }

    /// The largest window of this shape that is comfortable on its screen.
    private func fit(_ shape: NSSize) {
        window.contentAspectRatio = shape
        guard !window.styleMask.contains(.fullScreen), let screen = window.screen ?? NSScreen.main else { return }
        let area = screen.visibleFrame.size
        let bar = window.frame.height - window.contentLayoutRect.height
        let width = min(area.width * 0.85, (area.height * 0.9 - bar) * shape.width / shape.height)
        let size = NSSize(width: width.rounded(), height: (width * shape.height / shape.width).rounded())
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: window.frame.midX - frame.width / 2, y: window.frame.midY - frame.height / 2)
        window.setFrame(window.constrainFrameRect(frame, to: screen), display: true)
    }

    // MARK: - Title bar

    private func addTitleBarControls() {
        monitors.controlSize = .small
        monitors.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        monitors.isHidden = true
        monitors.target = self
        monitors.action = #selector(pickMonitor)
        monitors.toolTip = localized("PC monitor to show")
        audioButton.isBordered = false
        audioButton.target = self
        audioButton.action = #selector(toggleAudio)
        refreshAudioButton()
        let stack = NSStackView(views: [monitors, audioButton])
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 10)
        stack.frame = NSRect(x: 0, y: 0, width: 220, height: 28)
        stack.alignment = .centerY
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        // Pushed to the edge, whether the monitor list shows or not.
        stack.insertArrangedSubview(NSView(), at: 0)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = stack
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)
    }

    private func refreshAudioButton() {
        let title = audioOn ? localized("Mute the PC") : localized("Play the PC's sound")
        audioButton.image = NSImage(systemSymbolName: audioOn ? "speaker.wave.2.fill" : "speaker.slash.fill", accessibilityDescription: title)
        audioButton.toolTip = title
    }

    @objc private func toggleAudio() {
        audioOn.toggle()
        refreshAudioButton()
        onAudio?(audioOn)
        onSend?(["type": "pc_options", "audio": audioOn])
        window.makeFirstResponder(view)
    }

    @objc private func pickMonitor() {
        guard let id = monitors.selectedItem?.representedObject as? String, id != config?.monitor else { return }
        onSend?(["type": "pc_options", "monitor": id])
        window.makeFirstResponder(view)
    }

    // MARK: - Keyboard

    /// Before the app sees them, for two reasons: ⌘Q and ⌘W would act on
    /// Cyclop, and AppKit never delivers the key-up of a key released while
    /// ⌘ is down — after ⌘C, C would stay pressed on the PC.
    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.window.isKeyWindow, self.window.attachedSheet == nil else { return false }
                // The one shortcut kept here: the usual full-screen one.
                if event.type == .keyDown, event.keyCode == CGKeyCode(kVK_ANSI_F),
                   event.modifierFlags.intersection(.deviceIndependentFlagsMask).isSuperset(of: [.control, .command]) {
                    if !event.isARepeat { self.window.toggleFullScreen(nil) }
                    return true
                }
                self.view.key(event)
                return true
            }
            return handled ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    // MARK: - Window

    func windowDidResignKey(_ notification: Notification) {
        view.releaseAll()
    }

    /// Full screen fills the display whatever its shape; the view leaves
    /// the bars.
    func windowWillEnterFullScreen(_ notification: Notification) {
        window.contentResizeIncrements = NSSize(width: 1, height: 1) // drops the aspect ratio
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        fit(view.pixelSize.width > 0 ? view.pixelSize : NSSize(width: 16, height: 9))
    }

    func windowWillClose(_ notification: Notification) {
        removeKeyMonitor()
        view.releaseAll()
        NSApp.setActivationPolicy(.accessory)
        onClose?()
    }
}

/// The picture and the mouse over it.
@MainActor
final class DeskBeamPCView: NSView {
    var onSend: (([String: Any]) -> Void)?
    /// Input goes to the PC only while there is one.
    var isLive = true
    var pixelSize = NSSize.zero {
        didSet { needsLayout = true; window?.invalidateCursorRects(for: self) }
    }
    /// Shown over a dimmed picture; nil when all is well.
    var message: String? {
        didSet {
            label.stringValue = message ?? ""
            label.isHidden = message == nil
            video.opacity = message == nil ? 1 : 0.35
        }
    }

    /// Mac wheel points to protocol wheel units, 120 to a notch: a notch
    /// scrolls three lines on a PC, about 60 points here. To taste.
    private static let wheelScale = 2.0
    /// A wheel without fine steps reports lines.
    private static let pointsPerLine = 20.0
    private static let maxCursors = 256

    private let video: AVSampleBufferDisplayLayer
    private let label = NSTextField(labelWithString: "")
    private var heldModifiers: Set<UInt16> = []
    private var cursors: [String: (image: CGImage, hotSpot: NSPoint)] = [:]
    private var cursorHash: String?
    private var cursorVisible = true
    private let isISO = KBGetLayoutType(Int16(LMGetKbdType())) == OSType(kKeyboardISO)

    private static let hiddenCursor = NSCursor(image: NSImage(size: NSSize(width: 1, height: 1), flipped: false) { _ in true }, hotSpot: .zero)

    init(video: AVSampleBufferDisplayLayer) {
        self.video = video
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        layer?.addSublayer(video)
        label.textColor = .white
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.alignment = .center
        label.maximumNumberOfLines = 3
        label.lineBreakMode = .byWordWrapping
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseMoved], owner: self))
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.frame = bounds
        CATransaction.commit()
    }

    /// Where the picture is, bars in full screen left out.
    private var pictureRect: NSRect {
        pixelSize.width > 0 && pixelSize.height > 0 ? AVMakeRect(aspectRatio: pixelSize, insideRect: bounds) : bounds
    }

    private func send(_ message: [String: Any]) {
        if isLive { onSend?(message) }
    }

    // MARK: Mouse

    private func mouse(_ kind: String, _ event: NSEvent, _ more: [String: Any] = [:]) {
        let rect = pictureRect
        guard rect.width > 0, rect.height > 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        // Clamped: a drag that leaves the window ends at the PC's edge.
        var message: [String: Any] = [
            "type": "input", "kind": kind,
            "x": min(max((point.x - rect.minX) / rect.width, 0), 1),
            "y": min(max((point.y - rect.minY) / rect.height, 0), 1),
        ]
        message.merge(more) { $1 }
        send(message)
    }

    override func mouseMoved(with event: NSEvent) { mouse("mouse_move", event) }
    override func mouseDragged(with event: NSEvent) { mouse("mouse_move", event) }
    override func rightMouseDragged(with event: NSEvent) { mouse("mouse_move", event) }
    override func otherMouseDragged(with event: NSEvent) { mouse("mouse_move", event) }
    override func mouseDown(with event: NSEvent) { mouse("mouse_down", event, ["button": 0]) }
    override func mouseUp(with event: NSEvent) { mouse("mouse_up", event, ["button": 0]) }
    override func rightMouseDown(with event: NSEvent) { mouse("mouse_down", event, ["button": 2]) }
    override func rightMouseUp(with event: NSEvent) { mouse("mouse_up", event, ["button": 2]) }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { mouse("mouse_down", event, ["button": 1]) }
    }
    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { mouse("mouse_up", event, ["button": 1]) }
    }

    override func scrollWheel(with event: NSEvent) {
        let unit = Self.wheelScale * (event.hasPreciseScrollingDeltas ? 1 : Self.pointsPerLine)
        let dx = -event.scrollingDeltaX * unit, dy = -event.scrollingDeltaY * unit
        if dx != 0 || dy != 0 { mouse("wheel", event, ["dx": dx, "dy": dy]) }
    }

    // MARK: Keys

    func key(_ event: NSEvent) {
        guard let code = DeskBeamInputMap.pcCode(forKeyCode: event.keyCode, isISO: isISO) else { return }
        guard event.type == .flagsChanged else {
            sendKey(code, down: event.type == .keyDown, isRepeat: event.type == .keyDown && event.isARepeat)
            return
        }
        if event.keyCode == UInt16(kVK_CapsLock) {
            // One event per change of the light, no release.
            sendKey(code, down: true)
            sendKey(code, down: false)
            return
        }
        // The flags only say "some Shift": the key itself is down if it was
        // not, and its kind is still held.
        let kind: NSEvent.ModifierFlags
        switch Int(event.keyCode) {
        case kVK_Shift, kVK_RightShift: kind = .shift
        case kVK_Control, kVK_RightControl: kind = .control
        case kVK_Option, kVK_RightOption: kind = .option
        case kVK_Command, kVK_RightCommand: kind = .command
        default: return
        }
        let down = event.modifierFlags.contains(kind) && !heldModifiers.contains(event.keyCode)
        if down { heldModifiers.insert(event.keyCode) } else { heldModifiers.remove(event.keyCode) }
        sendKey(code, down: down)
    }

    private func sendKey(_ code: String, down: Bool, isRepeat: Bool = false) {
        send(["type": "input", "kind": down ? "key_down" : "key_up", "code": code, "repeat": isRepeat])
    }

    func releaseAll() {
        heldModifiers.removeAll()
        send(["type": "release_all"])
    }

    // MARK: Pointer

    /// The PC's pointer, drawn by this Mac: it moves with the hand, not
    /// with the picture.
    func applyCursor(_ message: [String: Any]) {
        cursorVisible = message["visible"] as? Bool ?? true
        if cursorVisible, let hash = message["hash"] as? String {
            if let cursor = Self.decodeCursor(message) {
                if cursors.count >= Self.maxCursors { cursors.removeAll() }
                cursors[hash] = cursor
            }
            cursorHash = hash
        }
        window?.invalidateCursorRects(for: self)
    }

    private static func decodeCursor(_ message: [String: Any]) -> (image: CGImage, hotSpot: NSPoint)? {
        guard let width = (message["width"] as? NSNumber)?.intValue, let height = (message["height"] as? NSNumber)?.intValue,
              (1...DeskBeamCursorBitmap.maxSide).contains(width), (1...DeskBeamCursorBitmap.maxSide).contains(height),
              let rgba = (message["rgba"] as? String).flatMap({ Data(base64Encoded: $0) }), rgba.count == width * height * 4,
              let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { return nil }
        let hotX = (message["hotX"] as? NSNumber)?.intValue ?? 0, hotY = (message["hotY"] as? NSNumber)?.intValue ?? 0
        return (image, NSPoint(x: min(max(hotX, 0), width - 1), y: min(max(hotY, 0), height - 1)))
    }

    override func resetCursorRects() {
        guard isLive, message == nil else { return }
        guard cursorVisible else { return addCursorRect(pictureRect, cursor: Self.hiddenCursor) }
        guard let cursorHash, let cursor = cursors[cursorHash], pixelSize.width > 0 else { return }
        // As large as it is in the picture, but never too small to find.
        let scale = max(pictureRect.width / pixelSize.width, 0.5)
        let size = NSSize(width: CGFloat(cursor.image.width) * scale, height: CGFloat(cursor.image.height) * scale)
        addCursorRect(pictureRect, cursor: NSCursor(
            image: NSImage(cgImage: cursor.image, size: size),
            hotSpot: NSPoint(x: cursor.hotSpot.x * scale, y: cursor.hotSpot.y * scale)
        ))
    }
}
