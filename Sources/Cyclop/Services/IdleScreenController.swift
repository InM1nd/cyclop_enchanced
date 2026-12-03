import AppKit
import Combine
import SwiftUI
import QuartzCore

/// Gates whether the idle Canvas should keep ticking. Kept separate from the
/// window so heavy drawing stops before the host is torn down.
@MainActor
final class IdleScreenSession: ObservableObject {
    /// When false, TimelineView stops and Canvas stays blank.
    @Published private(set) var isLive = false

    /// Fired once when the scene has something on screen worth fading in.
    var onReady: (() -> Void)?

    func start() { isLive = true }
    func stop() { isLive = false }

    func markReady() {
        let ready = onReady
        onReady = nil
        ready?()
    }
}

/// Claims the whole screen so clicks never fall through to Finder while the
/// overlay is up. Dismisses only on a complete click that started here.
private final class IdleClickCatcher: NSView {
    var onDismiss: (() -> Void)?
    var armed = false
    private var downInside = false

    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { armed }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        downInside = armed
    }

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if armed, downInside, bounds.contains(point) {
            onDismiss?()
        }
        downInside = false
    }
}

/// Fullscreen ASCII overlay that keeps the display awake.
@MainActor
final class IdleScreenController: NSObject {
    static let shared = IdleScreenController()

    /// Open: the desktop sinks into black, then the scene rises out of it
    /// with a slight settle. Close mirrors it faster — content first, then
    /// the black lifts while the content is still going, so nothing pops.
    ///
    /// Everything runs as Core Animation on layers, which the render server
    /// drives off the main thread. The old NSWindow alpha fade ran on the
    /// main thread next to the Canvas, so heavy styles made it stutter, and
    /// it forced the scene to switch on/off abruptly around the fade.
    private enum Motion {
        static let backdropIn: CFTimeInterval = 0.42
        static let contentDelay: CFTimeInterval = 0.18
        static let contentIn: CFTimeInterval = 0.85
        static let contentOut: CFTimeInterval = 0.3
        static let backdropOutDelay: CFTimeInterval = 0.18
        static let backdropOut: CFTimeInterval = 0.42
        static let readyTimeout: TimeInterval = 1.5
        static let settleScale: CGFloat = 1.025
        static let exitScale: CGFloat = 0.985

        /// Material-style standard curve: soft start, long soft landing.
        static let standard = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1)
        /// Ease-out-quint: arrives quickly, then glides in.
        static let glide = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
        /// Ease-in for leaving: barely moves, then goes.
        static let leave = CAMediaTimingFunction(controlPoints: 0.55, 0, 0.75, 0.2)

        static var closeDuration: TimeInterval { max(contentOut, backdropOutDelay + backdropOut) }
    }

    private var window: NSWindow?
    private var catcher: IdleClickCatcher?
    private var backdrop: NSView?
    private var content: NSView?
    private var displayCaffeinate: Process?
    private var keyMonitor: Any?
    private var globalKeyMonitor: Any?
    private let sessions = ProcessMonitorStore()
    private let stats = SystemStatsStore()
    private var session: IdleScreenSession?
    private var hideWork: DispatchWorkItem?
    private var isClosing = false
    private var styleWatch: AnyCancellable?

    private(set) var isActive = false

    private override init() {
        super.init()
        styleWatch = IdleScreenSettings.shared.$style.sink { [weak self] style in
            guard let self, !self.isActive else { return }
            self.stats.setRate(style == .system ? .background : .off)
        }
    }

    func toggle() {
        isActive ? hide() : show()
    }

    /// Open after the current click finishes, so that mouse-up cannot punch
    /// through a half-built overlay onto the desktop.
    func show() {
        DispatchQueue.main.async { [weak self] in self?.present() }
    }

    private func present() {
        hideWork?.cancel()
        hideWork = nil
        if isActive, !isClosing { return }
        if isClosing { teardown() }
        isClosing = false
        isActive = true

        sessions.setActive(true)
        sessions.reload()
        stats.setRate(IdleScreenSettings.shared.style == .system ? .live : .off)

        let session = IdleScreenSession()
        self.session = session

        let screen = NSScreen.main ?? NSScreen.screens.first
        let frame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        // Transparent window: the black is a layer we can fade on its own.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.ignoresMouseEvents = false
        window.acceptsMouseMovedEvents = false

        let catcher = IdleClickCatcher(frame: CGRect(origin: .zero, size: frame.size))
        catcher.autoresizingMask = [.width, .height]
        catcher.wantsLayer = true
        catcher.onDismiss = { [weak self] in self?.hide() }
        catcher.armed = false

        let hosting = NSHostingView(
            rootView: IdleScreenView(
                sessions: sessions,
                stats: stats,
                settings: IdleScreenSettings.shared,
                session: session
            )
        )
        hosting.frame = catcher.bounds
        hosting.autoresizingMask = [.width, .height]
        hosting.wantsLayer = true

        let backdrop = NSView(frame: catcher.bounds)
        backdrop.autoresizingMask = [.width, .height]
        backdrop.wantsLayer = true
        backdrop.layer?.backgroundColor = NSColor.black.cgColor
        backdrop.alphaValue = 0
        hosting.alphaValue = 0
        catcher.addSubview(backdrop)
        catcher.addSubview(hosting)

        window.contentView = catcher
        window.setFrame(frame, display: true)
        window.orderFrontRegardless()
        self.window = window
        self.catcher = catcher
        self.backdrop = backdrop
        self.content = hosting

        // The scene starts drawing at once, invisible, so its first heavy
        // frame lands while the backdrop is still darkening — not as a hitch
        // at the moment it should appear.
        // Web-page styles report when their page has drawn; Canvas styles
        // draw on the first frame. Either way the scene fades in no earlier
        // than the backdrop allows, and no later than a stalled page allows.
        let opened = CACurrentMediaTime()
        var revealed = false
        let reveal = { [weak self, weak hosting] in
            guard let self, let hosting, !revealed, self.isActive, !self.isClosing else { return }
            revealed = true
            let delay = max(0, Motion.contentDelay - (CACurrentMediaTime() - opened))
            self.fade(hosting, to: 1, duration: Motion.contentIn, delay: delay, curve: Motion.glide)
            if !Self.reduceMotion {
                self.scale(hosting, from: Motion.settleScale, to: 1, duration: Motion.contentIn,
                           delay: delay, curve: Motion.glide)
            }
        }
        if IdleScreenSettings.shared.style.artwork != nil {
            session.onReady = reveal
            DispatchQueue.main.asyncAfter(deadline: .now() + Motion.readyTimeout, execute: reveal)
        } else {
            reveal()
        }
        session.start()
        fade(backdrop, to: 1, duration: Motion.backdropIn, curve: Motion.standard)

        installEscMonitors()
        startDisplayCaffeinate()
        armClicksAfterOpeningGesture()
    }

    func hide() {
        hide(animated: true)
    }

    func hide(animated: Bool) {
        guard isActive else { return }
        if isClosing, animated { return }
        isClosing = true
        catcher?.armed = false
        hideWork?.cancel()
        removeEscMonitors()

        guard animated, let backdrop, let content else {
            teardown()
            return
        }

        // The scene keeps moving while it fades — freezing it first is what
        // made the old close look like a cut.
        fade(content, to: 0, duration: Motion.contentOut, curve: Motion.leave)
        if !Self.reduceMotion {
            scale(content, from: 1, to: Motion.exitScale, duration: Motion.contentOut, curve: Motion.leave, holdEnd: true)
        }
        fade(backdrop, to: 0, duration: Motion.backdropOut, delay: Motion.backdropOutDelay, curve: Motion.standard)
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.contentOut) { [weak self] in
            guard let self, self.isClosing else { return }
            self.session?.stop()
        }
        let work = DispatchWorkItem { [weak self] in
            self?.teardown()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.closeDuration + 0.03, execute: work)
    }

    // MARK: - Layer animation

    private static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Opacity from wherever the layer is on screen right now, so reversing
    /// mid-animation continues instead of jumping.
    private func fade(_ view: NSView, to value: CGFloat, duration: CFTimeInterval,
                      delay: CFTimeInterval = 0, curve: CAMediaTimingFunction) {
        guard let layer = view.layer else {
            view.alphaValue = value
            return
        }
        let current = layer.presentation()?.opacity ?? layer.opacity
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = current
        animation.toValue = Float(value)
        animation.duration = duration
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        animation.fillMode = .backwards
        animation.timingFunction = curve
        view.alphaValue = value
        layer.add(animation, forKey: "idle.fade")
    }

    /// Scales around the view's centre. AppKit owns the layer's model
    /// geometry, so the model transform stays identity and only the
    /// animation (held at its end when leaving) carries the scale.
    private func scale(_ view: NSView, from: CGFloat, to: CGFloat, duration: CFTimeInterval,
                       delay: CFTimeInterval = 0, curve: CAMediaTimingFunction, holdEnd: Bool = false) {
        guard let layer = view.layer else { return }
        let size = layer.bounds.size
        let dx = (0.5 - layer.anchorPoint.x) * size.width
        let dy = (0.5 - layer.anchorPoint.y) * size.height
        func transform(_ s: CGFloat) -> CATransform3D {
            var t = CATransform3DMakeTranslation(dx, dy, 0)
            t = CATransform3DScale(t, s, s, 1)
            return CATransform3DTranslate(t, -dx, -dy, 0)
        }
        let animation = CABasicAnimation(keyPath: "transform")
        animation.fromValue = NSValue(caTransform3D: transform(from))
        animation.toValue = NSValue(caTransform3D: transform(to))
        animation.duration = duration
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        animation.timingFunction = curve
        animation.fillMode = holdEnd ? .both : .backwards
        animation.isRemovedOnCompletion = !holdEnd
        layer.add(animation, forKey: "idle.scale")
    }

    // MARK: - Click arming

    private func armClicksAfterOpeningGesture() {
        func arm() {
            guard isActive, !isClosing else { return }
            if NSEvent.pressedMouseButtons & 1 != 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { arm() }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self, self.isActive, !self.isClosing else { return }
                self.catcher?.armed = true
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { arm() }
    }

    private func installEscMonitors() {
        removeEscMonitors()
        let handler: (NSEvent) -> Void = { [weak self] event in
            if event.keyCode == 53 { self?.hide() }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                handler(event)
                return nil
            }
            return event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            handler(event)
        }
    }

    private func removeEscMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
    }

    private func teardown() {
        hideWork = nil
        removeEscMonitors()
        window?.orderOut(nil)
        window = nil
        catcher = nil
        backdrop = nil
        content = nil
        session = nil
        sessions.setActive(false)
        stats.setRate(IdleScreenSettings.shared.style == .system ? .background : .off)
        stopDisplayCaffeinate()
        isActive = false
        isClosing = false
    }

    // MARK: - Display awake

    /// Separate from Settings' lid-closed `caffeinate -s`: this one only
    /// covers the display for as long as the idle screen is up.
    private func startDisplayCaffeinate() {
        stopDisplayCaffeinate()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        // -d display, -i idle sleep. Lid-closed system sleep stays on SleepManager.
        task.arguments = ["-di"]
        do {
            try task.run()
            displayCaffeinate = task
        } catch {
            NSLog("Cyclop: idle screen caffeinate failed: \(error.localizedDescription)")
        }
    }

    private func stopDisplayCaffeinate() {
        guard let task = displayCaffeinate else { return }
        if task.isRunning { task.terminate() }
        displayCaffeinate = nil
    }
}
