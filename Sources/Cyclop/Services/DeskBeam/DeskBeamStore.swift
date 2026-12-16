import AppKit
import CyclopLogic
import Foundation

/// DeskBeam for the panel and the menu: one-click mirroring of this Mac's
/// screen to a paired Windows PC.
///
/// A singleton, not a view-model field: the notch view model is rebuilt
/// whenever displays change, and plugging in a monitor must not drop the
/// stream or move the server to another port. The server runs from launch —
/// it is an idle socket until a PC connects — so the Windows tray agent is
/// always connected and the share is one click away. Capture runs only while
/// streaming.
@MainActor
final class DeskBeamStore: ObservableObject {
    static let shared = DeskBeamStore()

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
    @Published var lastError: String?

    var isConnected: Bool { connectedClient != nil }

    private let server = DeskBeamServer()
    private let capture = DeskBeamCapture()
    private var activity: NSObjectProtocol?
    private var started = false

    private init() {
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
        if isStreaming { stopStreaming(notifyPeer: false) }
        server.stop()
    }

    func refresh() {
        hasScreenPermission = CGPreflightScreenCaptureAccess()
        refreshDisplays()
        if let port = port { localAddress = DeskBeamServer.localIPv4().map { "\($0):\(port)" } }
    }

    private var port: UInt16?

    private func refreshDisplays() {
        availableDisplays = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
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
        let displayID = selectedDisplayID
        let target = Self.targetSize(display: displayID, client: client)
        let token = DeskBeamAuth.randomHex(bytes: 16)
        isStreaming = true
        activity = ProcessInfo.processInfo.beginActivity(
            options: .idleDisplaySleepDisabled,
            reason: "DeskBeam screen sharing"
        )
        Task {
            do {
                try await capture.start(display: displayID, targetSize: target)
                // Stopped while the capture was still spinning up.
                guard isStreaming else { return await capture.stop() }
                server.beginSession(token: token, width: target.width, height: target.height)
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
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        Task { await capture.stop() }
    }

    func requestScreenPermission() {
        // Asks once; after a refusal only System Settings can change it.
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        hasScreenPermission = CGPreflightScreenCaptureAccess()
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
        case .keyframeNeeded:
            capture.forceKeyframe()
        }
    }
}
