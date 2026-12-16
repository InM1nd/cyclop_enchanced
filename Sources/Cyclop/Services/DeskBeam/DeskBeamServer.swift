import CyclopLogic
import Foundation
import Network
import SystemConfiguration

/// DeskBeam wire protocol v2.3, Mac side: one WebSocket listener for the
/// control channel (pairing, auth, stream start/stop), the video channel
/// (HEVC or H.264 access units and cursor shapes out, remote input and
/// frame acks in) and the optional audio
/// channel (PCM out; on the video channel when absent), advertised over
/// Bonjour so the Windows tray agent finds the Mac without typing an address.
///
/// Every connection is opened by Windows, so the Windows firewall never asks.
/// All state lives on one serial queue; events reach the owner on the main
/// thread — except remote input, which is handed over right on the queue.
final class DeskBeamServer: @unchecked Sendable {
    static let serviceType = "_deskbeam._tcp"
    static let preferredPort: UInt16 = 57820
    static let pairingLifetime: TimeInterval = 5 * 60
    /// Wrong codes before the current one is thrown away. Six digits for five
    /// minutes is otherwise a short loop away from guessed on a LAN.
    static let maxPairingAttempts = 5
    /// A keyframe at 40 Mbps is several frames' worth of bytes: with only
    /// two in flight, one IDR made every next delta "late" and asked for
    /// another IDR — a keyframe storm. Scaled with the frame rate so 120 fps
    /// keeps the same ~100 ms of slack as 60 fps had.
    static func maxFramesInFlight(fps: Int) -> Int { max(6, fps / 10) }
    /// Audio's own budget — 16 packets, a few hundred ms — so a burst of large video
    /// frames never starves the sound.
    static let maxAudioInFlight = 16

    enum Mode: String {
        case mirror, extend
    }

    struct Client: Equatable {
        var id: String
        var name: String
        var width: Int
        var height: Int
        /// Listed `"hevc"` in `codecs` (protocol v2.1). Older viewers send
        /// no list and get H.264.
        var supportsHEVC = false
        /// Listed `"hevc10"`: decodes HEVC Main 10 (protocol v2.3).
        var supportsHEVC10 = false
    }

    struct PairedClient: Codable, Equatable, Identifiable {
        var clientId: String
        var clientName: String
        var sharedSecret: String
        var id: String { clientId }
    }

    enum Event {
        case listening(port: UInt16)
        case failed(String)
        case controlConnected(Client)
        case controlDisconnected
        case pairedClientsChanged([PairedClient])
        /// A pairing code was spent.
        case paired
        case viewerClosed
        case videoDisconnected
        /// The viewer needs a fresh IDR: it just attached or asked for one.
        case keyframeNeeded
        /// Frames were dropped under backpressure while the viewer kept
        /// decoding: an LTR refresh will do, an IDR if there is none.
        case recoveryNeeded
        /// Text copied on the PC (protocol §8), already size-checked.
        case clipboardReceived(String)
    }

    /// Called on the main thread.
    var onEvent: ((Event) -> Void)?
    /// One remote `input` message, already checked against the session and
    /// the control switch. Called on the server's queue — a mouse move
    /// should not wait its turn behind the main thread. Set before `start`.
    var onInput: (([String: Any]) -> Void)?
    /// The viewer decoded every frame up to this `seq` (protocol §5.2).
    /// Called on the server's queue, like `onInput`. Set before `start`.
    var onFrameAck: ((UInt32) -> Void)?

    let deviceName: String
    private(set) var deviceId: String
    private var paired: [PairedClient]

    private let queue = DispatchQueue(label: "com.cyclop.deskbeam.server")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: Connection] = [:]
    private var control: Connection?
    private var video: Connection?
    /// The viewer's dedicated sound socket (protocol §4), so audio never
    /// queues behind a large keyframe. Older viewers never open one.
    private var audio: Connection?

    private var pairingCode: String?
    private var pairingExpiresAt = Date.distantPast
    private var pairingFailures = 0

    private var sessionToken: String?
    /// The encoder's latest `video_config`, already serialized. Kept from
    /// whenever it arrives — the first keyframe can beat `beginSession` —
    /// until the session ends.
    private var videoConfig: Data?
    /// The encoder's half of `video_config`, kept so the options can be
    /// folded in fresh each time.
    private var encoderConfig: [String: Any]?
    private var audioEnabled = false
    private var controlEnabled = false
    private var fps = 60
    /// The pointer's current shape (protocol §5.1): its hash, and the full
    /// message with the bitmap for a viewer that has not had it yet.
    private var cursor: (hash: String, full: Data, short: Data)?

    private final class Connection {
        enum Role { case unknown, control, video, audio }
        let nw: NWConnection
        var role = Role.unknown
        var client: Client?
        var nonce: String?
        var authenticated = false
        // Video only.
        var sentConfig: Data?
        /// Nothing but an IDR decodes: a new viewer, or one that asked.
        var waitingForKeyframe = true
        /// Deltas were dropped: an IDR or an LTR refresh decodes.
        var waitingForRecovery = false
        /// A recovery to ask for once the socket has drained.
        var recoveryOwed = false
        /// Cursor bitmaps this viewer already has, by hash.
        var sentCursors: Set<String> = []
        var inFlight = 0
        var audioInFlight = 0
        init(_ nw: NWConnection) { self.nw = nw }
    }

    init() {
        deviceName = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
        let stored = Self.load()
        deviceId = stored?.deviceId ?? DeskBeamAuth.randomHex(bytes: 6)
        paired = stored?.clients ?? []
        if stored == nil { save() }
    }

    var pairedClients: [PairedClient] { queue.sync { paired } }

    // MARK: - Listener

    func start() {
        queue.async { self.listen(on: Self.preferredPort) }
    }

    func stop() {
        queue.sync {
            if let control { send(["type": "stream_stop"], on: control) }
            sessionToken = nil
            controlEnabled = false
            audioEnabled = false
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.nw.cancel() }
            connections.removeAll()
            control = nil
            video = nil
            audio = nil
        }
    }

    /// The PC's link right now: Ethernet, or a USB-C/Thunderbolt bridge,
    /// gets the higher bitrate; Wi-Fi and anything else the lower one.
    var isWiredConnection: Bool {
        queue.sync { control?.nw.currentPath?.usesInterfaceType(.wiredEthernet) == true }
    }

    private func listen(on port: UInt16?) {
        // Nagle off: it held small frames back for up to 200 ms waiting
        // for an ACK, which read as stutter on the PC.
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        // Wi-Fi WMM video access category; accepted connections inherit it.
        parameters.serviceClass = .interactiveVideo
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 4 << 20
        parameters.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)

        let listener: NWListener
        do {
            if let port, let endpoint = NWEndpoint.Port(rawValue: port) {
                listener = try NWListener(using: parameters, on: endpoint)
            } else {
                listener = try NWListener(using: parameters)
            }
        } catch {
            if port != nil { return listen(on: nil) }
            emit(.failed(error.localizedDescription))
            return
        }
        listener.service = NWListener.Service(
            name: deviceName,
            type: Self.serviceType,
            txtRecord: NWTXTRecord(["v": "1", "name": deviceName, "id": deviceId])
        )
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.listener === listener else { return }
            switch state {
            case .ready:
                if let actual = listener.port?.rawValue { self.emit(.listening(port: actual)) }
            case .failed(let error):
                listener.cancel()
                self.listener = nil
                // A busy default port only shows up here, not at init.
                if port != nil {
                    self.listen(on: nil)
                } else {
                    self.emit(.failed(error.localizedDescription))
                }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] nw in self?.accept(nw) }
        self.listener = listener
        listener.start(queue: queue)
    }

    private func accept(_ nw: NWConnection) {
        let connection = Connection(nw)
        connections[ObjectIdentifier(connection)] = connection
        nw.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled: self.drop(connection)
            default: break
            }
        }
        nw.start(queue: queue)
        receive(on: connection)
    }

    private func drop(_ connection: Connection) {
        guard connections.removeValue(forKey: ObjectIdentifier(connection)) != nil else { return }
        connection.nw.cancel()
        if control === connection {
            control = nil
            emit(.controlDisconnected)
        }
        if video === connection {
            video = nil
            emit(.videoDisconnected)
        }
        if audio === connection { audio = nil }
    }

    private func receive(on connection: Connection) {
        connection.nw.receiveMessage { [weak self, weak connection] data, context, _, error in
            guard let self, let connection else { return }
            if error != nil || (data == nil && context?.isFinal == true) { return self.drop(connection) }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch metadata?.opcode {
            case .text?:
                if let data { self.handle(data, from: connection) }
            case .close?:
                return self.drop(connection)
            default:
                break
            }
            guard self.connections[ObjectIdentifier(connection)] != nil else { return }
            self.receive(on: connection)
        }
    }

    // MARK: - Messages

    private func handle(_ data: Data, from connection: Connection) {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = message["type"] as? String else { return }
        switch connection.role {
        case .unknown:
            guard type == "hello" else { return drop(connection) }
            switch message["role"] as? String {
            case "control": helloControl(message, on: connection)
            case "video": helloVideo(message, on: connection)
            case "audio": helloAudio(message, on: connection)
            default: drop(connection)
            }
        case .control:
            handleControl(type, message, on: connection)
        case .video:
            switch type {
            case "request_keyframe":
                connection.waitingForKeyframe = true
                emit(.keyframeNeeded)
            case "frame_ack":
                guard video === connection, sessionToken != nil,
                      let seq = (message["seq"] as? NSNumber).flatMap({ UInt32(exactly: $0.int64Value) }) else { return }
                onFrameAck?(seq)
            case "input":
                // Only the current viewer of a live session, and only with
                // control switched on — this is someone else moving the mouse.
                guard controlEnabled, sessionToken != nil, video === connection else { return }
                onInput?(message)
            default:
                break
            }
        case .audio:
            // Send-only: nothing the viewer says here is acted on.
            break
        }
    }

    private func helloControl(_ message: [String: Any], on connection: Connection) {
        connection.role = .control
        connection.client = Client(
            id: message["clientId"] as? String ?? "",
            name: message["clientName"] as? String ?? "",
            width: Self.int(message["screenWidth"]) ?? 0,
            height: Self.int(message["screenHeight"]) ?? 0,
            supportsHEVC: (message["codecs"] as? [String])?.contains("hevc") == true,
            supportsHEVC10: (message["codecs"] as? [String])?.contains("hevc10") == true
        )
        let nonce = DeskBeamAuth.randomHex(bytes: 32)
        connection.nonce = nonce
        send([
            "type": "challenge",
            "nonce": nonce,
            "deviceId": deviceId,
            "deviceName": deviceName,
            "pairingActive": pairingIsActive,
        ], on: connection)
    }

    private func handleControl(_ type: String, _ message: [String: Any], on connection: Connection) {
        if type == "ping" {
            send(["type": "pong", "ts": message["ts"] ?? 0], on: connection)
            return
        }
        guard connection.authenticated else {
            switch type {
            case "auth": authenticate(message, on: connection)
            case "pair": pair(message, on: connection)
            default: break
            }
            return
        }
        switch type {
        case "display_info":
            connection.client?.width = Self.int(message["width"]) ?? connection.client?.width ?? 0
            connection.client?.height = Self.int(message["height"]) ?? connection.client?.height ?? 0
            if control === connection, let client = connection.client { emit(.controlConnected(client)) }
        case "viewer_closed":
            if control === connection { emit(.viewerClosed) }
        case "clipboard":
            // Only the current PC; oversized text is dropped, not truncated.
            guard control === connection, let text = message["text"] as? String,
                  !text.isEmpty, text.utf8.count <= DeskBeamClipboard.maxBytes else { return }
            emit(.clipboardReceived(text))
        default:
            break
        }
    }

    private func authenticate(_ message: [String: Any], on connection: Connection) {
        let clientId = message["clientId"] as? String ?? connection.client?.id ?? ""
        guard let nonce = connection.nonce,
              let hmac = message["hmac"] as? String,
              let index = paired.firstIndex(where: { $0.clientId == clientId }),
              DeskBeamAuth.verify(hmac: hmac, secret: paired[index].sharedSecret, nonce: nonce)
        else {
            send(["type": "auth_required", "pairingActive": pairingIsActive], on: connection)
            return
        }
        // A nonce answers once.
        connection.nonce = nil
        if let name = message["clientName"] as? String, !name.isEmpty, paired[index].clientName != name {
            paired[index].clientName = name
            save()
            emit(.pairedClientsChanged(paired))
        }
        connection.client?.id = clientId
        connection.client?.name = paired[index].clientName
        send(["type": "auth_ok", "deviceId": deviceId, "deviceName": deviceName], on: connection)
        promote(connection)
    }

    private func pair(_ message: [String: Any], on connection: Connection) {
        let code = message["code"] as? String ?? ""
        let clientId = message["clientId"] as? String ?? ""
        guard pairingIsActive, let expected = pairingCode, !clientId.isEmpty,
              DeskBeamAuth.constantTimeEquals(code, expected)
        else {
            if pairingIsActive {
                pairingFailures += 1
                if pairingFailures >= Self.maxPairingAttempts { pairingCode = nil }
            }
            send(["type": "pair_error", "reason": "Invalid or expired pairing code"], on: connection)
            return
        }
        pairingCode = nil
        let name = message["clientName"] as? String ?? connection.client?.name ?? clientId
        let secret = DeskBeamAuth.randomHex(bytes: 32)
        paired.removeAll { $0.clientId == clientId }
        paired.append(PairedClient(clientId: clientId, clientName: name, sharedSecret: secret))
        save()
        emit(.pairedClientsChanged(paired))
        emit(.paired)
        connection.client?.id = clientId
        connection.client?.name = name
        send([
            "type": "pair_ok",
            "sharedSecret": secret,
            "deviceId": deviceId,
            "deviceName": deviceName,
        ], on: connection)
        promote(connection)
    }

    /// The newest authenticated control connection wins: a PC that
    /// reconnected after sleep should not wait out its own stale socket.
    private func promote(_ connection: Connection) {
        connection.authenticated = true
        if let old = control, old !== connection {
            control = nil
            drop(old)
        }
        control = connection
        if let client = connection.client { emit(.controlConnected(client)) }
    }

    private func helloVideo(_ message: [String: Any], on connection: Connection) {
        guard let token = sessionToken, control != nil,
              DeskBeamAuth.constantTimeEquals(message["sessionToken"] as? String ?? "", token)
        else { return drop(connection) }
        connection.role = .video
        if let old = video, old !== connection { drop(old) }
        video = connection
        sendConfigIfNeeded(to: connection)
        sendCursorIfNeeded(to: connection)
        emit(.keyframeNeeded)
    }

    private func helloAudio(_ message: [String: Any], on connection: Connection) {
        guard let token = sessionToken, control != nil,
              DeskBeamAuth.constantTimeEquals(message["sessionToken"] as? String ?? "", token)
        else { return drop(connection) }
        connection.role = .audio
        if let old = audio, old !== connection { drop(old) }
        audio = connection
    }

    // MARK: - Pairing

    private var pairingIsActive: Bool { pairingCode != nil && Date() < pairingExpiresAt }

    /// A fresh six-digit code, valid for five minutes or one successful pair.
    func beginPairing() -> (code: String, expiresAt: Date) {
        queue.sync {
            let code = DeskBeamAuth.pairingCode()
            pairingCode = code
            pairingExpiresAt = Date().addingTimeInterval(Self.pairingLifetime)
            pairingFailures = 0
            return (code, pairingExpiresAt)
        }
    }

    func cancelPairing() {
        queue.async { self.pairingCode = nil }
    }

    func removeClient(_ clientId: String) {
        queue.async {
            self.paired.removeAll { $0.clientId == clientId }
            self.save()
            self.emit(.pairedClientsChanged(self.paired))
            if let control = self.control, control.client?.id == clientId { self.drop(control) }
        }
    }

    // MARK: - Streaming

    /// `audio` and `control` land on this queue before `stream_start` goes
    /// out, so input that follows it is never refused for a stale switch.
    func beginSession(token: String, width: Int, height: Int, mode: Mode, codec: String, fps: Int, audio: Bool, control: Bool) {
        queue.async {
            self.sessionToken = token
            self.audioEnabled = audio
            self.controlEnabled = control
            self.fps = fps
            self.rebuildVideoConfig()
            guard let connection = self.control else { return }
            self.send([
                "type": "stream_start",
                "sessionToken": token,
                "wsPort": Int(self.listener?.port?.rawValue ?? Self.preferredPort),
                "mode": mode.rawValue,
                "codec": codec,
                "fps": fps,
                "width": width,
                "height": height,
                "audio": audio,
                "control": control,
            ], on: connection)
        }
    }

    /// Audio or control switched mid-stream: no restart, both sockets hear it.
    func sendStreamOptions(audio: Bool, control: Bool) {
        queue.async {
            self.audioEnabled = audio
            self.controlEnabled = control
            guard self.sessionToken != nil else { return }
            let message: [String: Any] = ["type": "stream_options", "audio": audio, "control": control]
            if let connection = self.control { self.send(message, on: connection) }
            if let video = self.video, video.sentConfig != nil { self.send(message, on: video) }
            if control, let video = self.video { self.sendCursorIfNeeded(to: video) }
            // Not re-sent now — only with the next keyframe, which a changed
            // config would make the viewer wait for anyway.
            self.rebuildVideoConfig()
        }
    }

    /// Text copied on this Mac, to the authenticated PC (protocol §8).
    func sendClipboard(_ text: String) {
        guard text.utf8.count <= DeskBeamClipboard.maxBytes else { return }
        queue.async {
            guard let control = self.control, control.authenticated else { return }
            self.send(["type": "clipboard", "text": text], on: control)
        }
    }

    func endSession(notifyPeer: Bool) {
        queue.async {
            self.sessionToken = nil
            self.audioEnabled = false
            self.controlEnabled = false
            self.encoderConfig = nil
            self.videoConfig = nil
            self.cursor = nil
            if notifyPeer, let control = self.control { self.send(["type": "stream_stop"], on: control) }
            if let video = self.video { self.drop(video) }
            if let audio = self.audio { self.drop(audio) }
        }
    }

    /// From the encoder, ahead of every keyframe. A viewer hears it again
    /// only when it changed.
    func setVideoConfig(codec: String, codecType: String, width: Int, height: Int, fps: Int) {
        queue.async {
            // Can beat `beginSession`: the encoder's rate is the truth.
            self.fps = fps
            var config: [String: Any] = ["type": "video_config", "codec": codec, "codecType": codecType, "width": width, "height": height, "fps": fps]
            if codecType == "hevc10" { config["bitDepth"] = 10 }
            self.encoderConfig = config
            self.rebuildVideoConfig()
            if let video = self.video { self.sendConfigIfNeeded(to: video) }
        }
    }

    private func rebuildVideoConfig() {
        guard var config = encoderConfig else { return }
        config["audio"] = audioEnabled
        config["control"] = controlEnabled
        videoConfig = try? JSONSerialization.data(withJSONObject: config, options: .sortedKeys)
    }

    private func sendConfigIfNeeded(to video: Connection) {
        guard let videoConfig, video.sentConfig != videoConfig else { return }
        send(videoConfig, on: video)
        video.sentConfig = videoConfig
    }

    /// One header-prefixed access unit. Nothing binary goes out before the
    /// config, and after any dropped delta nothing but a keyframe — or an
    /// LTR refresh, which references only what the viewer acknowledged —
    /// does: the decoder on the other side would only paint garbage from a
    /// broken reference chain.
    func sendFrame(_ frame: Data, isKeyframe: Bool, isRecovery: Bool = false) {
        queue.async {
            guard let video = self.video, video.sentConfig != nil else { return }
            if isKeyframe {
                video.waitingForKeyframe = false
                video.waitingForRecovery = false
                video.recoveryOwed = false
            } else if isRecovery {
                if video.waitingForKeyframe { return }
                video.waitingForRecovery = false
                video.recoveryOwed = false
            } else {
                if video.waitingForKeyframe || video.waitingForRecovery { return }
                if video.inFlight >= Self.maxFramesInFlight(fps: self.fps) {
                    // Asked for once the socket drains: a repair pushed into
                    // a full pipe only fills it again, and asks for another.
                    video.waitingForRecovery = true
                    video.recoveryOwed = true
                    return
                }
            }
            video.inFlight += 1
            let context = NWConnection.ContentContext(
                identifier: "frame",
                metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)]
            )
            video.nw.send(content: frame, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self, weak video] _ in
                guard let self, let video else { return }
                video.inFlight -= 1
                if video.inFlight == 0, video.recoveryOwed {
                    video.recoveryOwed = false
                    self.emit(.recoveryNeeded)
                }
            })
        }
    }

    /// One audio packet. Counted on its own, never against video's frames:
    /// a burst of big frames (fast motion) must not cut the sound. Dropped
    /// only when audio itself is that far behind — late sound is worse than
    /// a gap. On the audio socket when the viewer opened one; else on the
    /// video socket (v1.0/v1.1 viewers), and only once a picture has gone out.
    func sendAudio(_ packet: Data) {
        queue.async {
            guard self.audioEnabled,
                  let target = self.audio ?? self.video.flatMap({ $0.sentConfig != nil ? $0 : nil }),
                  target.audioInFlight < Self.maxAudioInFlight else { return }
            target.audioInFlight += 1
            let context = NWConnection.ContentContext(
                identifier: "audio",
                metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)]
            )
            target.nw.send(content: packet, contentContext: context, isComplete: true, completion: .contentProcessed { [weak target] _ in
                target?.audioInFlight -= 1
            })
        }
    }

    /// The pointer changed shape (protocol §5.1). The bitmap goes to each
    /// viewer once; after that, only the hash. Only while control is on —
    /// that is when the PC draws its own pointer.
    func setCursor(hash: String, width: Int, height: Int, hotX: Int, hotY: Int, rgba: Data) {
        queue.async {
            guard self.cursor?.hash != hash else { return }
            let short: [String: Any] = ["type": "cursor", "visible": true, "hash": hash]
            var full = short
            full["width"] = width
            full["height"] = height
            full["hotX"] = hotX
            full["hotY"] = hotY
            full["rgba"] = rgba.base64EncodedString()
            guard let fullData = try? JSONSerialization.data(withJSONObject: full),
                  let shortData = try? JSONSerialization.data(withJSONObject: short) else { return }
            self.cursor = (hash, fullData, shortData)
            if let video = self.video { self.sendCursorIfNeeded(to: video) }
        }
    }

    private func sendCursorIfNeeded(to video: Connection) {
        guard controlEnabled, sessionToken != nil, let cursor else { return }
        if video.sentCursors.insert(cursor.hash).inserted {
            send(cursor.full, on: video)
        } else {
            send(cursor.short, on: video)
        }
    }

    // MARK: - Plumbing

    private func send(_ object: [String: Any], on connection: Connection) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        send(data, on: connection)
    }

    private func send(_ data: Data, on connection: Connection) {
        let context = NWConnection.ContentContext(
            identifier: "text",
            metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
        )
        connection.nw.send(content: data, contentContext: context, isComplete: true, completion: .idempotent)
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }

    private static func int(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    // MARK: - Persistence

    private struct Stored: Codable {
        var deviceId: String
        var clients: [PairedClient]
    }

    private static let url = Support.file("deskbeam.json")

    private static func load() -> Stored? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Stored.self, from: data)
    }

    /// Holds the shared secrets, so owner-only — and set on every write,
    /// because an atomic replace makes a new file with default permissions.
    private func save() {
        guard let data = try? JSONEncoder().encode(Stored(deviceId: deviceId, clients: paired)) else { return }
        let path = Self.url.path
        do {
            try data.write(to: Self.url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        } catch {
            NSLog("Cyclop: DeskBeam could not save pairings: \(error.localizedDescription)")
        }
    }

    // MARK: - Address

    /// First IPv4 on en0, else on any other up, non-loopback interface —
    /// for typing into the Windows agent when Bonjour cannot get through.
    static func localIPv4() -> String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var wired: String?, other: String?
        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let entry = pointer.pointee
            guard let addr = entry.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let name = String(cString: entry.ifa_name)
            if name == "en0" { return ip }
            if name.hasPrefix("en") { wired = wired ?? ip } else { other = other ?? ip }
        }
        return wired ?? other
    }
}
