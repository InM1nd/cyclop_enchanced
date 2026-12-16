import AppKit
import ApplicationServices
import CyclopLogic
import DeskBeamVirtualDisplay
import Foundation

/// DeskBeam for the panel and the menu: one-click sharing of this Mac's
/// screen — mirrored, or as a second monitor sized to the PC's — to a
/// paired Windows PC, with its sound and, if allowed, its mouse and keys.
///
/// A singleton, not a view-model field: the notch view model is rebuilt
/// whenever displays change, and plugging in a monitor must not drop the
/// stream or move the server to another port. The server runs from launch —
/// it is an idle socket until a PC connects — so the Windows tray agent is
/// always connected and the share is one click away. Capture runs only while
/// streaming. The virtual display Extend adds fires the same screen change
/// that rebuilds the view model — nothing here depends on it.
@MainActor
final class DeskBeamStore: ObservableObject {
    static let shared = DeskBeamStore()

    typealias Mode = DeskBeamServer.Mode

    struct Display: Identifiable, Equatable {
        let id: CGDirectDisplayID
        let name: String
    }

    @Published private(set) var isStreaming = false
    @Published private(set) var connectedClient: DeskBeamServer.Client?
    @Published private(set) var pairedClients: [DeskBeamServer.PairedClient] = []
    @Published private(set) var pairingCode: String?
    /// The countdown is drawn from this by the pane's own clock: a published
    /// per-second tick would redraw the whole island for one label.
    @Published private(set) var pairingExpiresAt: Date?
    @Published private(set) var availableDisplays: [Display] = []
    @Published var selectedDisplayID: CGDirectDisplayID = CGMainDisplayID()
    @Published private(set) var localAddress: String?
    @Published private(set) var hasScreenPermission = CGPreflightScreenCaptureAccess()
    @Published private(set) var hasAccessibilityPermission = AXIsProcessTrusted()
    @Published var lastError: String?

    /// Preferences, kept so the one-click header button shares the way the
    /// user last set it up. Mode applies from the next share; audio and
    /// control switch live.
    @Published var mode: Mode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: Self.modeKey) }
    }
    @Published var audioEnabled: Bool {
        didSet {
            UserDefaults.standard.set(audioEnabled, forKey: Self.audioKey)
            guard isStreaming, audioEnabled != oldValue else { return }
            capture.setAudio(audioEnabled)
            server.sendStreamOptions(audio: audioEnabled, control: controlEnabled)
        }
    }
    @Published var controlEnabled: Bool {
        didSet {
            UserDefaults.standard.set(controlEnabled, forKey: Self.controlKey)
            if controlEnabled { hasAccessibilityPermission = AXIsProcessTrusted() }
            guard isStreaming, controlEnabled != oldValue else { return }
            if !controlEnabled { input.reset() }
            server.sendStreamOptions(audio: audioEnabled, control: controlEnabled)
        }
    }

    private static let modeKey = "deskBeamMode"
    private static let audioKey = "deskBeamAudio"
    private static let controlKey = "deskBeamControl"

    var isConnected: Bool { connectedClient != nil }

    private let server = DeskBeamServer()
    private let capture = DeskBeamCapture()
    private let input = DeskBeamInput()
    /// Extend mode's second monitor; it exists exactly while this is held.
    private var virtualDisplay: DeskBeamVirtualDisplay?
    private var activity: NSObjectProtocol?
    private var started = false

    private init() {
        let defaults = UserDefaults.standard
        mode = Mode(rawValue: defaults.string(forKey: Self.modeKey) ?? "") ?? .mirror
        audioEnabled = defaults.object(forKey: Self.audioKey) as? Bool ?? true
        controlEnabled = defaults.bool(forKey: Self.controlKey)
        pairedClients = server.pairedClients
        server.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        // Frames never touch the main thread: encoder straight to socket.
        capture.onConfig = { [server] codec, width, height in
            server.setVideoConfig(codec: codec, width: width, height: height)
        }
        capture.onFrame = { [server] frame, isKeyframe in
            server.sendFrame(frame, isKeyframe: isKeyframe)
        }
        capture.onAudio = { [server] packet in
            server.sendAudio(packet)
        }
        server.onInput = { [input] message in
            input.handle(message)
        }
        capture.onStopped = { [weak self] error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.isStreaming else { return }
                    self.lastError = error.localizedDescription
                    self.stopStreaming()
                }
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        refreshDisplays()
        server.start()
    }

    /// Quit: the PC hears `stream_stop` and the display may sleep again.
    func shutdown() {
        // Now, not after the capture's async stop: the app is going away.
        let display = virtualDisplay
        if isStreaming { stopStreaming(notifyPeer: false) }
        server.stop()
        display?.invalidate()
    }

    /// Permissions included: TCC sends no notification when they change.
    func refresh() {
        hasScreenPermission = CGPreflightScreenCaptureAccess()
        hasAccessibilityPermission = AXIsProcessTrusted()
        refreshDisplays()
        if let port = port { localAddress = DeskBeamServer.localIPv4().map { "\($0):\(port)" } }
    }

    private var port: UInt16?

    /// Real screens only: the virtual one is Extend's, not something to mirror.
    private func refreshDisplays() {
        let virtualID = virtualDisplay?.displayID
        availableDisplays = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  CGDirectDisplayID(number.uint32Value) != virtualID else { return nil }
            return Display(id: CGDirectDisplayID(number.uint32Value), name: screen.localizedName)
        }
        if !availableDisplays.contains(where: { $0.id == selectedDisplayID }) {
            selectedDisplayID = CGMainDisplayID()
        }
    }

    // MARK: - Streaming

    func toggleStreaming() {
        if isStreaming {
            stopStreaming()
            return
        }
        lastError = nil
        guard let client = connectedClient else {
            lastError = localized("No PC connected. Open DeskBeam on Windows or pair a PC.")
            return
        }
        hasScreenPermission = CGPreflightScreenCaptureAccess()
        guard hasScreenPermission else {
            lastError = localized("Cyclop needs Screen Recording permission to share the screen.")
            return
        }
        refreshDisplays()
        let mode = self.mode
        var displayID = selectedDisplayID
        var target = Self.targetSize(display: displayID, client: client)
        if mode == .extend {
            // The PC's own pixels: a monitor the shape of the PC's fills it
            // edge to edge. HiDPI from 1440p up offers a sharp @2x mode next
            // to the native one; 1080p stays 1:1, or the UI comes out giant.
            let width = client.width > 0 ? client.width : 1920
            let height = client.height > 0 ? client.height : 1080
            guard let display = DeskBeamVirtualDisplay(
                name: client.name.isEmpty ? "DeskBeam" : client.name,
                width: UInt32(width), height: UInt32(height),
                hiDPI: width >= 2560, refreshRate: 60
            ) else {
                lastError = localized("This Mac could not add a second display. Use Mirror instead.")
                return
            }
            virtualDisplay = display
            displayID = display.displayID
            target = DeskBeamGeometry.fitSize(sourceWidth: width, sourceHeight: height, maxWidth: 4096, maxHeight: 2304)
        }
        let token = DeskBeamAuth.randomHex(bytes: 16)
        let audio = audioEnabled
        isStreaming = true
        activity = ProcessInfo.processInfo.beginActivity(
            options: .idleDisplaySleepDisabled,
            reason: "DeskBeam screen sharing"
        )
        Task {
            do {
                try await capture.start(display: displayID, targetSize: target, audio: audio, waitForDisplay: mode == .extend)
                // Stopped while the capture was still spinning up.
                guard isStreaming else { return await capture.stop() }
                input.setDisplay(displayID)
                server.beginSession(
                    token: token, width: target.width, height: target.height,
                    mode: mode, audio: audioEnabled, control: controlEnabled
                )
                // Switched while starting: the capture took the old value.
                if audioEnabled != audio { capture.setAudio(audioEnabled) }
            } catch {
                guard isStreaming else { return }
                lastError = error.localizedDescription
                stopStreaming(notifyPeer: false)
            }
        }
    }

    func stopStreaming(notifyPeer: Bool = true) {
        guard isStreaming else { return }
        isStreaming = false
        server.endSession(notifyPeer: notifyPeer)
        input.setDisplay(nil)
        input.reset()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        // The display goes once nothing captures it any more.
        let display = virtualDisplay
        virtualDisplay = nil
        Task {
            await capture.stop()
            display?.invalidate()
        }
    }

    func requestScreenPermission() {
        // Asks once; after a refusal only System Settings can change it.
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        hasScreenPermission = CGPreflightScreenCaptureAccess()
    }

    /// Remote control posts events as this app, which macOS only allows
    /// with Accessibility. The prompt also puts Cyclop on that list.
    func requestAccessibilityPermission() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if !AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        hasAccessibilityPermission = AXIsProcessTrusted()
    }

    /// The display's real pixels fitted into the PC's screen, capped at what
    /// H.264 encoders accept.
    private static func targetSize(display: CGDirectDisplayID, client: DeskBeamServer.Client) -> (width: Int, height: Int) {
        let mode = CGDisplayCopyDisplayMode(display)
        let sourceWidth = mode?.pixelWidth ?? CGDisplayPixelsWide(display)
        let sourceHeight = mode?.pixelHeight ?? CGDisplayPixelsHigh(display)
        let maxWidth = client.width > 0 ? min(client.width, 4096) : 1920
        let maxHeight = client.height > 0 ? min(client.height, 2304) : 1080
        return DeskBeamGeometry.fitSize(sourceWidth: sourceWidth, sourceHeight: sourceHeight, maxWidth: maxWidth, maxHeight: maxHeight)
    }

    // MARK: - Pairing

    func beginPairing() {
        let pairing = server.beginPairing()
        pairingCode = pairing.code
        pairingExpiresAt = pairing.expiresAt
    }

    func cancelPairing() {
        server.cancelPairing()
        pairingCode = nil
        pairingExpiresAt = nil
    }

    func removeClient(_ clientId: String) {
        server.removeClient(clientId)
    }

    // MARK: - Server events

    private func handle(_ event: DeskBeamServer.Event) {
        switch event {
        case .listening(let port):
            self.port = port
            localAddress = DeskBeamServer.localIPv4().map { "\($0):\(port)" }
        case .failed(let message):
            lastError = message
        case .controlConnected(let client):
            connectedClient = client
            lastError = nil
        case .controlDisconnected:
            connectedClient = nil
            // No control channel, no way to tell the PC anything more.
            stopStreaming(notifyPeer: false)
        case .pairedClientsChanged(let clients):
            pairedClients = clients
        case .paired:
            // A successful pair spends the code.
            pairingCode = nil
            pairingExpiresAt = nil
        case .viewerClosed:
            stopStreaming()
        case .videoDisconnected:
            input.reset()
        case .keyframeNeeded:
            capture.forceKeyframe()
        }
    }
}
