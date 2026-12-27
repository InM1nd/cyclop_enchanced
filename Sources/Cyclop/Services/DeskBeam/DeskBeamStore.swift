import AppKit
import ApplicationServices
import CyclopLogic
import DeskBeamVirtualDisplay
import Foundation
import os

/// DeskBeam for the panel and the menu: one-click sharing of this Mac's
/// screen — mirrored, or as a second monitor sized to the PC's — to a
/// paired Windows PC, with its sound and, if allowed, its mouse and keys —
/// and, the other way round, the PC's screen in a window here (Open PC).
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

    @Published private(set) var isStreaming = false {
        didSet {
            syncMacMute()
            syncCursor()
        }
    }
    /// Where Share goes, and Open PC if it can.
    @Published private(set) var connectedClient: DeskBeamServer.Client?
    /// Everything connected right now, `connectedClient` included.
    @Published private(set) var connectedClients: [DeskBeamServer.Client] = [] {
        didSet { syncClipboard() }
    }
    @Published private(set) var pairedClients: [DeskBeamServer.PairedClient] = []
    @Published private(set) var pairingCode: String?
    /// The countdown is drawn from this by the pane's own clock: a published
    /// per-second tick would redraw the whole island for one label.
    @Published private(set) var pairingExpiresAt: Date?
    @Published private(set) var availableDisplays: [Display] = []
    @Published var selectedDisplayID: CGDirectDisplayID = CGMainDisplayID()
    @Published private(set) var localAddress: String?
    @Published private(set) var hasScreenPermission = CGPreflightScreenCaptureAccess()
    @Published private(set) var hasAccessibilityPermission = DeskBeamStore.canPostEvents()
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
            syncMacMute()
            guard isStreaming, audioEnabled != oldValue else { return }
            capture.setAudio(audioEnabled)
            server.sendStreamOptions(audio: audioEnabled, control: remoteControl)
        }
    }
    @Published var controlEnabled: Bool {
        didSet {
            UserDefaults.standard.set(controlEnabled, forKey: Self.controlKey)
            refreshPermissions()
            syncCursor()
            guard isStreaming, controlEnabled != oldValue else { return }
            if !controlEnabled { input.reset() }
            // The PC draws its own pointer while it controls: none in the picture.
            capture.setCursorInVideo(!remoteControl)
            server.sendStreamOptions(audio: audioEnabled, control: remoteControl)
        }
    }

    /// Silence this Mac's speakers while its sound plays on the PC.
    @Published var autoMuteMac: Bool {
        didSet {
            UserDefaults.standard.set(autoMuteMac, forKey: Self.autoMuteKey)
            syncMacMute()
        }
    }

    /// Mirror onto a PC of another shape through a virtual display the
    /// PC's size, which the Mac's own screen then mirrors: the PC is filled
    /// edge to edge at 1:1 pixels, nothing cropped or stretched. Applies
    /// from the next share.
    @Published var matchPCAspect: Bool {
        didSet { UserDefaults.standard.set(matchPCAspect, forKey: Self.matchPCKey) }
    }

    /// Copied text goes both ways while a PC is connected (protocol §8).
    @Published var clipboardSyncEnabled: Bool {
        didSet {
            UserDefaults.standard.set(clipboardSyncEnabled, forKey: Self.clipboardKey)
            syncClipboard()
        }
    }

    /// 60 or 120. 120 paces evenly on 120/144/165 Hz PC monitors, where 60
    /// judders; applies from the next share.
    @Published var targetFPS: Int {
        didSet { UserDefaults.standard.set(targetFPS, forKey: Self.fpsKey) }
    }

    static let frameRates = [60, 120]

    enum PCSession { case none, opening, open }
    /// Open PC. Never at the same time as sharing.
    @Published private(set) var pcSession = PCSession.none
    private var pcToken: String?
    private var pcWindow: DeskBeamPCWindow?
    private var pcActivity: NSObjectProtocol?
    private let pcVideo = DeskBeamPCVideo()
    private let pcAudio = DeskBeamPCAudio()
    /// Until the PC's first `pc_config`: finding the screen, starting an
    /// encoder, two handshakes.
    private static let pcOpenTimeout: Duration = .seconds(15)
    private static let pcAudioKey = "deskBeamPCAudio"

    private static let modeKey = "deskBeamMode"
    private static let fpsKey = "deskBeamFPS"
    private static let matchPCKey = "deskBeamMatchPCAspect"
    private static let clipboardKey = "deskBeamClipboardSync"
    private static let autoMuteKey = "deskBeamAutoMuteMac"
    private static let audioKey = "deskBeamAudio"
    private static let controlKey = "deskBeamControl"

    var isConnected: Bool { connectedClient != nil }

    /// Control, where there is something to control with. A TV has no
    /// pointer of its own, so the Mac's has to be in the picture.
    private var remoteControl: Bool { controlEnabled && connectedClient?.isTV != true }

    /// The PC that Open PC opens: the current device, or — with a TV
    /// current — whichever PC allows it.
    var openablePC: DeskBeamServer.Client? {
        connectedClient?.allowsOpenPC == true ? connectedClient : connectedClients.first(where: \.allowsOpenPC)
    }

    private let server = DeskBeamServer()
    private let capture = DeskBeamCapture()
    private let input = DeskBeamInput()
    private let macMute = DeskBeamAudioMute()
    private let clipboard = DeskBeamClipboard()
    private lazy var cursor = DeskBeamCursor { [server] hash, width, height, hotX, hotY, rgba in
        server.setCursor(hash: hash, width: width, height: height, hotX: hotX, hotY: hotY, rgba: rgba)
    }
    /// Public in the unified log, unlike `NSLog`'s arguments: Match PC's
    /// geometry has to be readable from `log show` to be checked at all.
    private static let log = Logger(subsystem: "com.cyclop.app", category: "DeskBeam")
    /// Extend mode's second monitor, or Match PC's mirror master; it exists
    /// exactly while this is held.
    private var virtualDisplay: DeskBeamVirtualDisplay?
    /// Match PC: the real display mirroring `virtualDisplay` this session.
    /// Kept apart from `selectedDisplayID`, which the mirror set hides from
    /// `NSScreen` — unmirroring must hit this one.
    private var mirroredSourceID: CGDirectDisplayID?
    private var activity: NSObjectProtocol?
    /// The last share's capture stop and display release, while running.
    private var teardown: Task<Void, Never>?
    private var started = false
    private var toldOutdated = false

    private init() {
        let defaults = UserDefaults.standard
        mode = Mode(rawValue: defaults.string(forKey: Self.modeKey) ?? "") ?? .mirror
        audioEnabled = defaults.object(forKey: Self.audioKey) as? Bool ?? true
        controlEnabled = defaults.bool(forKey: Self.controlKey)
        autoMuteMac = defaults.object(forKey: Self.autoMuteKey) as? Bool ?? true
        matchPCAspect = defaults.object(forKey: Self.matchPCKey) as? Bool ?? true
        clipboardSyncEnabled = defaults.object(forKey: Self.clipboardKey) as? Bool ?? true
        let storedFPS = defaults.integer(forKey: Self.fpsKey)
        targetFPS = Self.frameRates.contains(storedFPS) ? storedFPS
            : (NSScreen.screens.contains { $0.maximumFramesPerSecond >= 120 } ? 120 : 60)
        pairedClients = server.pairedClients
        server.onEvent = { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        // Frames never touch the main thread: encoder straight to socket.
        capture.onConfig = { [server] codec, codecType, width, height, fps in
            server.setVideoConfig(codec: codec, codecType: codecType, width: width, height: height, fps: fps)
        }
        capture.onFrame = { [server] frame, isKeyframe, isRecovery in
            server.sendFrame(frame, isKeyframe: isKeyframe, isRecovery: isRecovery)
        }
        // Acks steer the encoder's LTRs: straight there, not via main.
        server.onFrameAck = { [capture] seq in
            capture.acknowledgeFrame(seq: seq)
        }
        capture.onAudio = { [server] packet in
            server.sendAudio(packet)
        }
        server.onInput = { [input] message in
            input.handle(message)
        }
        server.onPCFrame = { [pcVideo] frame, config in
            pcVideo.enqueue(frame, hevc: config.hevc)
        }
        server.onPCAudio = { [pcAudio] packet in
            pcAudio.play(packet)
        }
        server.onPCCursor = { [weak self] message in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.pcWindow?.applyCursor(message) }
            }
        }
        pcVideo.onNeedsKeyframe = { [server] in
            server.sendToPC(["type": "request_keyframe"])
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
        // Taken first, so the stop's own cleanup finds nothing left to do.
        let display = virtualDisplay
        let source = mirroredSourceID
        virtualDisplay = nil
        mirroredSourceID = nil
        if isStreaming { stopStreaming(notifyPeer: false) }
        pcAudio.stop()
        macMute.restore()
        clipboard.stop()
        server.stop()
        Self.release(display, mirroredSource: source)
    }

    /// Permissions included: TCC sends no notification when they change.
    func refresh() {
        refreshPermissions()
        refreshDisplays()
        if let port = port { localAddress = DeskBeamServer.localIPv4().map { "\($0):\(port)" } }
    }

    private var port: UInt16?

    /// Real screens only: the virtual one is Extend's, not something to mirror.
    private func refreshDisplays() {
        // Match PC hides the mirrored screen from `NSScreen`: left alone,
        // the selection would jump to the virtual display.
        guard mirroredSourceID == nil else { return }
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
        guard pcSession == .none else {
            lastError = localized("Close the PC's window first.")
            return
        }
        // The last share's display is still going away — while Match PC
        // unmirrors, the main display is the dying virtual one. Start after.
        if let teardown {
            Task {
                await teardown.value
                if !isStreaming { toggleStreaming() }
            }
            return
        }
        lastError = nil
        guard let client = connectedClient else {
            lastError = localized("Nothing is connected. Open DeskBeam on the PC or TV, or pair one.")
            return
        }
        refreshPermissions()
        guard hasScreenPermission else {
            lastError = localized("Cyclop needs Screen Recording permission to share the screen.")
            return
        }
        refreshDisplays()
        let mode = self.mode
        // One rate for display, capture and encoder; lowered to 60 below if
        // the virtual display refuses more.
        var fps = min(targetFPS, client.maxFPS ?? targetFPS)
        var displayID = selectedDisplayID
        var target = Self.targetSize(display: displayID, client: client)
        if mode == .extend {
            // The PC's own pixels: a monitor the shape of the PC's fills it
            // edge to edge. HiDPI from 1440p up offers a sharp @2x mode next
            // to the native one; 1080p stays 1:1, or the UI comes out giant.
            let width = client.width > 0 ? client.width : 2560
            let height = client.height > 0 ? client.height : 1440
            guard let display = Self.makeVirtualDisplay(
                name: client.name.isEmpty ? "DeskBeam" : client.name,
                width: width, height: height, hiDPI: width >= 2560, fps: &fps
            ) else {
                lastError = localized("This Mac could not add a second display. Use Mirror instead.")
                return
            }
            virtualDisplay = display
            displayID = display.displayID
            target = DeskBeamGeometry.fitSize(sourceWidth: width, sourceHeight: height, maxWidth: 4096, maxHeight: 2304)
        }
        let direct = (display: selectedDisplayID, target: target)
        let wantsMatch = mode == .mirror && matchPCAspect
        let token = DeskBeamAuth.randomHex(bytes: 16)
        let audio = audioEnabled
        let control = remoteControl
        let wired = server.isWiredConnection
        // The link's kind is this Mac's; a TV is on Wi-Fi whatever that is.
        let bitrate = client.isTV ? DeskBeamCapture.tvBitrate : wired ? DeskBeamCapture.wiredBitrate : DeskBeamCapture.wirelessBitrate
        NSLog("Cyclop: DeskBeam link wired=%d, HEVC %ld Mbps", wired ? 1 : 0, bitrate / 1_000_000)
        isStreaming = true
        server.reserve(client.id)
        activity = ProcessInfo.processInfo.beginActivity(
            options: .idleDisplaySleepDisabled,
            reason: "DeskBeam screen sharing"
        )
        Task {
            var displayID = displayID
            var target = target
            var rate = fps
            do {
                let codec: String
                var matching = false
                if wantsMatch, let matched = await beginMatchPC(source: displayID, client: client, fps: &rate) {
                    // The mirror set forms a moment after the call returns;
                    // capturing before it settles races the reconfiguration.
                    if await Self.waitForMirror(of: direct.display, onto: matched) {
                        matching = true
                        displayID = matched
                        // The PC's own size, never read back from the virtual
                        // display: macOS 26 answers NULL for its mode on
                        // later shares, and the fallback reads points.
                        target = DeskBeamGeometry.fitSize(sourceWidth: client.width, sourceHeight: client.height, maxWidth: 4096, maxHeight: 2304)
                        Self.logMirror(source: direct.display, master: matched, target: target)
                    } else if isStreaming {
                        Self.log.error("Match PC: display \(direct.display, privacy: .public) never mirrored \(matched, privacy: .public), sharing it directly")
                        endMatchPC()
                    }
                }
                // Stopped while Match PC was setting up.
                guard isStreaming else { return }
                do {
                    codec = try await capture.start(
                        display: displayID, targetSize: target, fps: rate, audio: audio,
                        hevc: client.supportsHEVC, hevc10: client.supportsHEVC10, showsCursor: !control, bitrate: bitrate, references: client.isTV ? DeskBeamCapture.tvReferences : nil,
                        waitForDisplay: mode == .extend || wantsMatch
                    )
                } catch where matching && isStreaming && mirroredSourceID != nil {
                    // Match PC would not capture: a plain mirror, never no share.
                    Self.log.error("Match PC capture failed (\(error.localizedDescription, privacy: .public)), mirroring directly at \(direct.target.width, privacy: .public)x\(direct.target.height, privacy: .public)")
                    endMatchPC()
                    (displayID, target) = direct
                    // Waited for: the screen rejoins the list once unmirrored.
                    codec = try await capture.start(
                        display: displayID, targetSize: target, fps: rate, audio: audio,
                        hevc: client.supportsHEVC, hevc10: client.supportsHEVC10, showsCursor: !control, bitrate: bitrate, references: client.isTV ? DeskBeamCapture.tvReferences : nil,
                        waitForDisplay: true
                    )
                }
                // Stopped while the capture was still spinning up.
                guard isStreaming else { return await capture.stop() }
                input.setDisplay(displayID)
                // Read now, not before the await: a switch flipped while the
                // capture started is what the session begins with.
                server.beginSession(
                    token: token, width: target.width, height: target.height,
                    mode: mode, codec: codec, fps: rate, audio: audioEnabled, control: remoteControl
                )
                // Switched while starting: the capture took the old value.
                if audioEnabled != audio { capture.setAudio(audioEnabled) }
                if remoteControl != control { capture.setCursorInVideo(!remoteControl) }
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
        let source = mirroredSourceID
        virtualDisplay = nil
        mirroredSourceID = nil
        teardown = Task {
            await capture.stop()
            Self.release(display, mirroredSource: source)
            teardown = nil
            if source != nil { refreshDisplays() }
        }
    }

    // MARK: - Open PC

    func togglePC() {
        if pcSession == .none { openPC() } else { closePC() }
    }

    private func openPC() {
        lastError = nil
        guard !isStreaming else {
            lastError = localized("Stop sharing first.")
            return
        }
        guard isConnected else {
            lastError = localized("Nothing is connected. Open DeskBeam on the PC or TV, or pair one.")
            return
        }
        guard let client = openablePC else {
            lastError = connectedClients.contains { !$0.isTV } ? Self.pcFailure("disabled") : localized("No PC is connected.")
            return
        }
        server.setTarget(client.id)
        // Left open by a session that ended by itself.
        pcWindow?.close()
        let token = DeskBeamAuth.randomHex(bytes: 16)
        let audio = UserDefaults.standard.object(forKey: Self.pcAudioKey) as? Bool ?? true
        let window = DeskBeamPCWindow(name: client.name, video: pcVideo.layer, audio: audio)
        window.onSend = { [server] in server.sendToPC($0) }
        window.onAudio = { UserDefaults.standard.set($0, forKey: Self.pcAudioKey) }
        window.onClose = { [weak self, weak window] in
            guard let self, self.pcWindow === window else { return }
            self.pcWindow = nil
            self.closePC()
        }
        pcVideo.reset()
        pcWindow = window
        pcToken = token
        pcSession = .opening
        pcActivity = ProcessInfo.processInfo.beginActivity(options: .idleDisplaySleepDisabled, reason: "DeskBeam Open PC")
        window.show()
        server.beginPC(token: token, fps: targetFPS, audio: audio)
        Task {
            try? await Task.sleep(for: Self.pcOpenTimeout)
            guard pcToken == token, pcSession == .opening else { return }
            failPC(localized("The PC did not answer."))
        }
    }

    /// The user is done: window and session go together.
    private func closePC() {
        endPCSession()
        pcWindow?.close()
        pcWindow = nil
    }

    /// Ended by something else: the window stays and says what.
    private func failPC(_ message: String) {
        guard pcSession != .none else { return }
        endPCSession()
        pcWindow?.end(message)
    }

    private func endPCSession() {
        guard pcSession != .none else { return }
        pcSession = .none
        // Before the server hears: its `pcEnded` is for a token we no longer hold.
        pcToken = nil
        // After the last packet, which would start the sound again.
        server.endPC { [pcAudio] in pcAudio.stop() }
        if let pcActivity { ProcessInfo.processInfo.endActivity(pcActivity) }
        pcActivity = nil
    }

    private static func pcFailure(_ reason: String?) -> String {
        switch reason {
        case nil: return localized("The PC ended the session.")
        case "disabled"?: return localized("Opening this PC is turned off in DeskBeam's settings on Windows.")
        case "no_encoder"?: return localized("The PC found no way to encode its screen.")
        case "capture_failed"?: return localized("The PC could not capture its screen.")
        case "locked"?: return localized("The PC is locked. Install the DeskBeam service on Windows to open it anyway.")
        default: return localized("Something went wrong on the PC.")
        }
    }

    // MARK: - Match PC

    /// The virtual display `source` now mirrors, or nil — PC of the same
    /// shape, unknown size, stopped meanwhile, or any refusal along the way
    /// — to share `source` directly. Nothing is left behind on failure.
    ///
    /// Waits before mirroring: configured in the same main-thread turn that
    /// created the display, the mirror named a master this process had not
    /// heard of yet — WindowServer logged `make mirror: 0x1 of primary: 0`,
    /// "No valid display config commands detected", the configuration
    /// failed, and every Match PC share fell back to the pillarboxed direct
    /// mirror. The display-added notifications arrive on the main run loop.
    private func beginMatchPC(source: CGDirectDisplayID, client: DeskBeamServer.Client, fps: inout Int) async -> CGDirectDisplayID? {
        let mode = CGDisplayCopyDisplayMode(source)
        let sourceWidth = mode?.pixelWidth ?? CGDisplayPixelsWide(source)
        let sourceHeight = mode?.pixelHeight ?? CGDisplayPixelsHigh(source)
        guard DeskBeamGeometry.aspectDiffers(
            width: sourceWidth, height: sourceHeight,
            otherWidth: client.width, otherHeight: client.height
        ) else {
            Self.log.notice("Match PC: \(sourceWidth, privacy: .public)x\(sourceHeight, privacy: .public) already the PC's shape")
            return nil
        }
        // The PC's own pixels at 1x: a 1440p monitor gets a 1440p desktop,
        // captured 1:1. 4K gets the @2x mode, or its text is too small to read.
        guard let display = Self.makeVirtualDisplay(
            name: client.name.isEmpty ? "DeskBeam" : client.name,
            width: client.width, height: client.height, hiDPI: client.width >= 3840, fps: &fps
        ) else {
            Self.log.error("Match PC could not create a \(client.width, privacy: .public)x\(client.height, privacy: .public) display")
            return nil
        }
        // Held from now, so a stop meanwhile removes it like any other.
        virtualDisplay = display
        let master = display.displayID
        func abandoned() -> Bool { !isStreaming || virtualDisplay !== display }
        func giveUp() -> CGDirectDisplayID? {
            if virtualDisplay === display { virtualDisplay = nil }
            display.invalidate()
            return nil
        }
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(50))
            if abandoned() { return giveUp() }
            if Self.isOnline(master) { break }
        }
        for attempt in 1...3 {
            if Self.mirror(source, onto: master) {
                mirroredSourceID = source
                let rate = fps
                Self.log.notice("Match PC: \(source, privacy: .public) mirrors \(master, privacy: .public) (\(client.width, privacy: .public)x\(client.height, privacy: .public) @ \(rate, privacy: .public) Hz), attempt \(attempt, privacy: .public)")
                return master
            }
            // A refusal right after the display appeared is worth another
            // try once the run loop has delivered what changed.
            try? await Task.sleep(for: .milliseconds(250))
            if abandoned() { return giveUp() }
        }
        return giveUp()
    }

    private static func isOnline(_ display: CGDirectDisplayID) -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains(display) && CGDisplayBounds(display).width > 0
    }

    /// One `source` → `master` mirror configuration, for the session.
    private static func mirror(_ source: CGDirectDisplayID, onto master: CGDirectDisplayID) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        let mirrored = CGConfigureDisplayMirrorOfDisplay(config, source, master)
        guard mirrored == .success else {
            log.error("Match PC mirror refused (\(mirrored.rawValue, privacy: .public))")
            CGCancelDisplayConfiguration(config)
            return false
        }
        // For the session, not for good: a crash removes the virtual display
        // with the process, and a logout forgets the mirror.
        let completed = CGCompleteDisplayConfiguration(config, .forSession)
        if completed != .success { log.error("Match PC mirror failed to apply (\(completed.rawValue, privacy: .public))") }
        return completed == .success
    }

    /// What the mirror set really is, for checking Match PC from the log:
    /// the master should be the virtual display at the PC's size.
    private static func logMirror(source: CGDirectDisplayID, master: CGDirectDisplayID, target: (width: Int, height: Int)) {
        let bounds = CGDisplayBounds(master)
        log.notice("""
            Match PC: source \(source, privacy: .public) mirrors \(CGDisplayMirrorsDisplay(source), privacy: .public), \
            primary \(CGDisplayPrimaryDisplay(source), privacy: .public), main \(CGMainDisplayID(), privacy: .public); \
            master \(master, privacy: .public) bounds \(Int(bounds.width), privacy: .public)x\(Int(bounds.height), privacy: .public), \
            pixels \(CGDisplayPixelsWide(master), privacy: .public)x\(CGDisplayPixelsHigh(master), privacy: .public); \
            encoding \(target.width, privacy: .public)x\(target.height, privacy: .public)
            """)
    }

    /// At `fps`, else at 60 — `fps` then reads 60, so capture and encoder
    /// never ask a display for frames it does not draw.
    private static func makeVirtualDisplay(name: String, width: Int, height: Int, hiDPI: Bool, fps: inout Int) -> DeskBeamVirtualDisplay? {
        func make(_ rate: Int) -> DeskBeamVirtualDisplay? {
            DeskBeamVirtualDisplay(name: name, width: UInt32(width), height: UInt32(height), hiDPI: hiDPI, refreshRate: Double(rate))
        }
        if let display = make(fps) { return display }
        guard fps != 60 else { return nil }
        NSLog("Cyclop: DeskBeam virtual display refused %d Hz, using 60", fps)
        fps = 60
        return make(60)
    }

    /// Match PC undone now, for the fallback to a direct mirror.
    private func endMatchPC() {
        let display = virtualDisplay
        let source = mirroredSourceID
        virtualDisplay = nil
        mirroredSourceID = nil
        Self.release(display, mirroredSource: source)
    }

    /// Unmirrors first, then removes the display — in that order on every
    /// path, so the Mac's screen is its own again before its master goes.
    private static func release(_ display: DeskBeamVirtualDisplay?, mirroredSource source: CGDirectDisplayID?) {
        if let source {
            var config: CGDisplayConfigRef?
            if CGBeginDisplayConfiguration(&config) == .success, let config {
                let status = CGConfigureDisplayMirrorOfDisplay(config, source, kCGNullDirectDisplay)
                if status == .success {
                    let completed = CGCompleteDisplayConfiguration(config, .forSession)
                    if completed != .success { NSLog("Cyclop: DeskBeam unmirror failed to apply (%d)", completed.rawValue) }
                } else {
                    NSLog("Cyclop: DeskBeam unmirror refused (%d)", status.rawValue)
                    CGCancelDisplayConfiguration(config)
                }
            }
        }
        display?.invalidate()
    }

    /// Up to two seconds for `source` to start mirroring `master`.
    private static func waitForMirror(of source: CGDirectDisplayID, onto master: CGDirectDisplayID) async -> Bool {
        for _ in 0..<20 {
            if CGDisplayMirrorsDisplay(source) == master { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func requestScreenPermission() {
        // Asks once; after a refusal only System Settings can change it.
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        hasScreenPermission = CGPreflightScreenCaptureAccess()
    }

    /// Only the two permission flags, each written only when it changed:
    /// the pane polls this while the Accessibility warning shows.
    func refreshPermissions() {
        let screen = CGPreflightScreenCaptureAccess()
        if screen != hasScreenPermission { hasScreenPermission = screen }
        let access = Self.canPostEvents()
        if access != hasAccessibilityPermission { hasAccessibilityPermission = access }
    }

    /// For a switch that reads on in System Settings but does nothing: the
    /// entry was granted to an older build's signature, and flipping it off
    /// and on keeps that signature. Deleting the entry is the only cure;
    /// the prompt right after adds Cyclop back as it is signed now.
    func resetAndRequestAccessibilityPermission() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.cyclop.app"
        Task {
            // Off the main thread, and finished before the prompt: asking
            // while the stale entry still exists answers from that entry.
            await Task.detached { Self.resetAccessibility(bundleID) }.value
            requestAccessibilityPermission()
        }
    }

    /// Best effort: a failure is logged and the prompt still follows.
    nonisolated private static func resetAccessibility(_ bundleID: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", bundleID]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            NSLog("Cyclop: DeskBeam tccutil did not run: \(error.localizedDescription)")
            return
        }
        // Read before waiting: a full pipe would otherwise never let it exit.
        let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        NSLog("Cyclop: DeskBeam tccutil reset Accessibility %@ exited %d %@", bundleID, process.terminationStatus, message)
    }

    /// Remote control posts events as this app, which macOS only allows
    /// with Accessibility. The prompt also puts Cyclop on that list.
    func requestAccessibilityPermission() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if !AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        // The event-posting gate has a prompt of its own; asked too, so
        // "Allow…" does something even when Accessibility already reads on.
        CGRequestPostEventAccess()
        hasAccessibilityPermission = Self.canPostEvents()
    }

    /// Both gates `CGEvent.post` goes through. A switch shown on in System
    /// Settings can still be off for this build — the entry is tied to the
    /// signature it was granted to — and then both read false.
    ///
    /// Both are logged whenever either changes: if they ever disagree, the
    /// log says which gate it was.
    private static func canPostEvents() -> Bool {
        let ax = AXIsProcessTrusted()
        let post = CGPreflightPostEventAccess()
        let state = (ax ? 1 : 0) | (post ? 2 : 0)
        if state != lastLoggedAccess {
            lastLoggedAccess = state
            NSLog("Cyclop: DeskBeam permissions ax=%d post=%d", ax ? 1 : 0, post ? 1 : 0)
        }
        return ax && post
    }

    private static var lastLoggedAccess = -1

    /// The user's pick among the connected devices, between sessions.
    func select(_ client: DeskBeamServer.Client) {
        guard !isStreaming, pcSession == .none else { return }
        lastError = nil
        server.setTarget(client.id)
    }

    /// Clipboard watched exactly while a PC is connected and sync is on.
    private func syncClipboard() {
        if clipboardSyncEnabled, connectedClients.contains(where: { !$0.isTV }) {
            clipboard.start { [server] text in server.sendClipboard(text) }
        } else {
            clipboard.stop()
        }
    }

    /// Speakers off exactly while sound goes to the PC; called from every
    /// switch it depends on, so each stop path puts them back.
    private func syncMacMute() {
        if isStreaming, audioEnabled, autoMuteMac { macMute.mute() } else { macMute.restore() }
    }

    /// The pointer's shape goes to the PC exactly while it draws its own:
    /// streaming with control on. No timer otherwise.
    private func syncCursor() {
        if isStreaming, remoteControl { cursor.start() } else { cursor.stop() }
    }

    /// The display's real pixels fitted into the PC's screen, capped at what
    /// the encoders accept. Never upscaled, never below the PC's own size
    /// unless the aspect differs: a 3024x1964 MacBook fits a 1440p PC as
    /// 2216x1440, pillarboxed — Match PC and Extend are the edge-to-edge
    /// options. Real displays only: a virtual one's mode can read NULL.
    private static func targetSize(display: CGDirectDisplayID, client: DeskBeamServer.Client) -> (width: Int, height: Int) {
        let mode = CGDisplayCopyDisplayMode(display)
        let sourceWidth = mode?.pixelWidth ?? CGDisplayPixelsWide(display)
        let sourceHeight = mode?.pixelHeight ?? CGDisplayPixelsHigh(display)
        let maxWidth = client.width > 0 ? min(client.width, 4096) : 2560
        let maxHeight = client.height > 0 ? min(client.height, 2304) : 1440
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
            failPC(localized("The connection to the PC was lost."))
            // No control channel, no way to tell the PC anything more.
            stopStreaming(notifyPeer: false)
        case .clientsChanged(let clients):
            if clients != connectedClients { connectedClients = clients }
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
        case .recoveryNeeded:
            capture.forceRecovery()
        case .clipboardReceived(let text):
            if clipboardSyncEnabled { clipboard.write(text) }
        case .outdatedPeer:
            // Once: it knocks every few seconds.
            if !toldOutdated { lastError = localized("The PC has an older DeskBeam. Update it on Windows, then pair again.") }
            toldOutdated = true
        case .pcConfig(let config, let token):
            guard token == pcToken else { return }
            pcSession = .open
            pcWindow?.apply(config)
        case .pcEnded(let token, let reason):
            guard token == pcToken else { return }
            failPC(Self.pcFailure(reason))
        }
    }
}
