import CyclopLogic
import Foundation
import Network
import SystemConfiguration

/// DeskBeam wire protocol v3, Mac side: one WebSocket listener for the
/// control channel (pairing, stream start/stop) and the media channels —
/// this screen going out (`video`, `audio`) or, for Open PC, the PC's
/// coming in (`pc_video`, `pc_audio`) — advertised over Bonjour so the
/// Windows tray agent finds the Mac without typing an address.
///
/// Every connection is opened by Windows, so the Windows firewall never
/// asks, and every one is encrypted and authenticated both ways before a
/// word of it is believed (`DeskBeamSecure`).
/// All state lives on one serial queue; events reach the owner on the main
/// thread — except remote input and the PC's media, handed over right on
/// the queue.
final class DeskBeamServer: @unchecked Sendable {
    static let serviceType = "_deskbeam._tcp"
    static let preferredPort: UInt16 = 57820
    static let pairingLifetime: TimeInterval = 5 * 60
    /// Wrong codes before the current one is thrown away.
    static let maxPairingAttempts = 5
    /// A keyframe at 40 Mbps is several frames' worth of bytes: with only
    /// two in flight, one IDR made every next delta "late" and asked for
    /// another IDR — a keyframe storm. Scaled with the frame rate so 120 fps
    /// keeps the same ~100 ms of slack as 60 fps had.
    static func maxFramesInFlight(fps: Int) -> Int { max(6, fps / 10) }
    /// Audio's own budget — 16 packets, a few hundred ms — so a burst of large video
    /// frames never starves the sound.
    static let maxAudioInFlight = 16
    /// For the clear-text opening and the hello after it.
    static let openingTimeout: TimeInterval = 10
    /// Opening frames are a few hundred bytes; before a peer has proved
    /// itself nothing bigger is even parsed.
    static let maxOpeningBytes = 4096
    /// Sockets that have not proved themselves yet. A PC opens three at most.
    static let maxUnproven = 16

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
        /// The PC lets paired Macs open it.
        var allowsOpenPC = false
        /// Its service is installed: UAC prompts and the lock screen work too.
        var secureDesktop = false
        /// DeskBeam on a TV: a screen and speakers, nothing to control the
        /// Mac with and no clipboard. It is connected only while it is open
        /// on the TV.
        var isTV = false
        /// The most frames a second it can show, if it said.
        var maxFPS: Int?
    }

    /// What the PC is sending during Open PC (protocol §6.2).
    struct PCConfig: Equatable {
        struct Monitor: Equatable, Identifiable {
            var id: String
            var name: String
        }
        var hevc: Bool
        var width: Int
        var height: Int
        var monitor: String
        var monitors: [Monitor]

        init?(_ message: [String: Any]) {
            guard let codec = message["codecType"] as? String, ["hevc", "h264"].contains(codec),
                  let width = DeskBeamServer.int(message["width"]), let height = DeskBeamServer.int(message["height"]),
                  (16...16384).contains(width), (16...16384).contains(height) else { return nil }
            hevc = codec == "hevc"
            self.width = width
            self.height = height
            monitor = message["monitor"] as? String ?? ""
            monitors = (message["monitors"] as? [[String: Any]] ?? []).prefix(16).compactMap {
                guard let id = $0["id"] as? String, !id.isEmpty else { return nil }
                return Monitor(id: id, name: $0["name"] as? String ?? id)
            }
        }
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
        /// The device a share goes to: a new one, or news about it.
        case controlConnected(Client)
        /// That device is gone, and any session with it. Another one may
        /// take its place right after.
        case controlDisconnected
        /// Every device connected right now.
        case clientsChanged([Client])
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
        /// A PC with a DeskBeam too old for the secure protocol knocked.
        case outdatedPeer
        /// Both name their session: one that arrives late must not act on
        /// the next.
        case pcConfig(PCConfig, token: String)
        /// Open PC is over, with the PC's reason if it gave one.
        case pcEnded(token: String, reason: String?)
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
    /// Open PC's picture (header and access unit, with the codec it was
    /// announced as), sound and pointer. On the server's queue, set before
    /// `start`.
    var onPCFrame: ((Data, PCConfig) -> Void)?
    var onPCAudio: ((Data) -> Void)?
    var onPCCursor: (([String: Any]) -> Void)?

    let deviceName: String
    private(set) var deviceId: String
    private var paired: [PairedClient]

    private let queue = DispatchQueue(label: "com.cyclop.deskbeam.server")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: Connection] = [:]
    /// Every authenticated control connection, by client id: a PC and a TV
    /// stay connected side by side.
    private var controls: [String: Connection] = [:]
    /// The one of `controls` that sessions run with. Never changes during one.
    private var control: Connection?
    /// The device a share is being set up for: capture takes seconds to
    /// start, and nothing that connects meanwhile may take its place.
    private var reserved: String?
    private var video: Connection?
    /// The viewer's dedicated sound socket (protocol §4), so audio never
    /// queues behind a large keyframe. Older viewers never open one.
    private var audio: Connection?

    /// Open PC: the live session's token, sockets and announced format.
    private var pcToken: String?
    private var pcVideo: Connection?
    private var pcAudio: Connection?
    private var pcConfig: PCConfig?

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
        enum Role { case unknown, control, video, audio, pcVideo, pcAudio }
        let nw: NWConnection
        var role = Role.unknown
        var client: Client?
        /// The opening (protocol §1.1): the PC said it speaks v3, then the
        /// handshake made `channel`. `clientId` is only a claim until the
        /// first sealed message opens, which is also when `role` is set.
        var greeted = false
        var clientId = ""
        var channel: DeskBeamSecureChannel?
        /// The code this connection is pairing with.
        var pairingCode: String?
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
            if pcToken != nil, let control { send(["type": "pc_stop"], on: control) }
            sessionToken = nil
            pcToken = nil
            controlEnabled = false
            audioEnabled = false
            listener?.cancel()
            listener = nil
            for connection in connections.values { connection.nw.cancel() }
            connections.removeAll()
            controls.removeAll()
            control = nil
            video = nil
            audio = nil
            pcVideo = nil
            pcAudio = nil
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
        ws.maximumMessageSize = DeskBeamSecureChannel.maxWireMessage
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
            txtRecord: NWTXTRecord(["v": "3", "name": deviceName, "id": deviceId])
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
        guard connections.values.filter({ $0.role == .unknown }).count < Self.maxUnproven else { return nw.cancel() }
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
        queue.asyncAfter(deadline: .now() + Self.openingTimeout) { [weak self, weak connection] in
            guard let self, let connection, connection.role == .unknown else { return }
            self.drop(connection)
        }
    }

    private func drop(_ connection: Connection) {
        guard connections.removeValue(forKey: ObjectIdentifier(connection)) != nil else { return }
        connection.nw.cancel()
        if video === connection {
            video = nil
            emit(.videoDisconnected)
        }
        if audio === connection { audio = nil }
        if pcAudio === connection { pcAudio = nil }
        if pcVideo === connection {
            pcVideo = nil
            finishPC(notifyPeer: true, reason: nil)
        }
        // Not when a newer connection of the same device took over.
        guard controls[connection.clientId] === connection else { return }
        controls[connection.clientId] = nil
        if control === connection {
            control = nil
            // The next target must not inherit this one's session.
            sessionToken = nil
            reserved = nil
            emit(.controlDisconnected)
            finishPC(notifyPeer: false, reason: nil)
            if let next = controls.values.first { target(next) }
        }
        emitClients()
    }

    private func receive(on connection: Connection) {
        connection.nw.receiveMessage { [weak self, weak connection] data, context, _, error in
            guard let self, let connection else { return }
            if error != nil || (data == nil && context?.isFinal == true) { return self.drop(connection) }
            let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch metadata?.opcode {
            case .text?:
                if let data { self.handleOpening(data, from: connection) }
            case .binary?:
                if let data { self.handleSealed(data, from: connection) }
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

    /// The clear-text opening. Nothing in it is trusted.
    private func handleOpening(_ data: Data, from connection: Connection) {
        guard connection.channel == nil, data.count <= Self.maxOpeningBytes,
              let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = message["type"] as? String else { return drop(connection) }
        switch type {
        case "hello" where !connection.greeted:
            guard Self.int(message["v"]) == 3 else {
                emit(.outdatedPeer)
                return drop(connection)
            }
            connection.greeted = true
            sendClear([
                "type": "welcome", "v": 3, "deviceId": deviceId, "deviceName": deviceName,
                "pairingActive": pairingIsActive,
            ], on: connection)
        case "noise" where connection.greeted:
            handshake(message, on: connection)
        default:
            drop(connection)
        }
    }

    private func handshake(_ message: [String: Any], on connection: Connection) {
        func refuse(_ reason: String) {
            sendClear(["type": "noise_error", "reason": reason], on: connection, thenClose: true)
        }
        guard let clientId = message["clientId"] as? String, UUID(uuidString: clientId) != nil,
              let first = (message["msg"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return drop(connection) }
        let pairing = message["pairing"] as? Bool ?? false
        let psk: Data
        if pairing {
            guard pairingIsActive, let code = pairingCode else { return refuse("pairing_inactive") }
            psk = DeskBeamPairingCode.psk(code)
            connection.pairingCode = code
        } else {
            guard let known = paired.first(where: { $0.clientId == clientId }),
                  let secret = DeskBeamAuth.unhex(known.sharedSecret), secret.count == 32 else { return refuse("unknown_client") }
            psk = secret
        }
        var handshake = DeskBeamHandshake(
            prologue: DeskBeamHandshake.prologue(deviceId: deviceId, clientId: clientId, pairing: pairing), psk: psk
        )
        do {
            let (reply, channel) = try handshake.respond(to: first)
            sendClear(["type": "noise", "msg": reply.base64EncodedString()], on: connection)
            connection.clientId = clientId
            connection.channel = channel
        } catch {
            if pairing {
                pairingFailures += 1
                if pairingFailures >= Self.maxPairingAttempts { pairingCode = nil }
            }
            refuse("bad_key")
        }
    }

    /// Everything after the opening. One message that does not open ends
    /// the connection: the counters cannot be brought back in step.
    private func handleSealed(_ data: Data, from connection: Connection) {
        guard connection.channel != nil, connection.role != .unknown || data.count <= Self.maxOpeningBytes,
              let (kind, payload) = try? connection.channel?.open(data) else { return drop(connection) }
        switch kind {
        case .json:
            handle(payload, from: connection)
        case .media:
            switch connection.role {
            case .pcVideo:
                if pcVideo === connection, let pcConfig { onPCFrame?(payload, pcConfig) }
            case .pcAudio:
                if pcAudio === connection { onPCAudio?(payload) }
            default:
                drop(connection)
            }
        }
    }

    private func handle(_ data: Data, from connection: Connection) {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = message["type"] as? String else { return }
        switch connection.role {
        case .unknown:
            guard type == "hello" else { return drop(connection) }
            // Pairing is for a control channel; media sockets belong to the
            // PC on it.
            let role = message["role"] as? String
            guard role == "control" || (connection.pairingCode == nil && control?.clientId == connection.clientId) else {
                return drop(connection)
            }
            switch role {
            case "control": helloControl(message, on: connection)
            case "video": helloVideo(message, on: connection)
            case "audio": helloAudio(message, on: connection)
            case "pc_video": helloPCVideo(message, on: connection)
            case "pc_audio": helloPCAudio(message, on: connection)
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
        case .pcVideo:
            guard pcVideo === connection else { return }
            switch type {
            case "pc_config":
                guard let pcToken, let config = PCConfig(message) else { return }
                pcConfig = config
                emit(.pcConfig(config, token: pcToken))
            case "cursor":
                onPCCursor?(message)
            default:
                break
            }
        case .audio, .pcAudio:
            // Sound only, one way: nothing said here is acted on.
            break
        }
    }

    /// The first sealed message: the PC is who it claims to be.
    private func helloControl(_ message: [String: Any], on connection: Connection) {
        let codecs = message["codecs"] as? [String] ?? []
        let host = message["host"] as? [String: Any]
        let reported = message["clientName"] as? String ?? ""
        var client = Client(
            id: connection.clientId,
            name: reported,
            width: Self.int(message["screenWidth"]) ?? 0,
            height: Self.int(message["screenHeight"]) ?? 0,
            supportsHEVC: codecs.contains("hevc"),
            supportsHEVC10: codecs.contains("hevc10"),
            allowsOpenPC: host?["available"] as? Bool ?? false,
            secureDesktop: host?["secureDesktop"] as? Bool ?? false,
            isTV: message["deviceType"] as? String == "tv",
            maxFPS: Self.int(message["maxFps"]).flatMap { (24...240).contains($0) ? $0 : nil }
        )
        var reply: [String: Any] = ["type": "auth_ok", "deviceId": deviceId, "deviceName": deviceName]
        if let code = connection.pairingCode {
            // Spent, replaced or cancelled since the handshake.
            guard pairingIsActive, code == pairingCode else { return drop(connection) }
            pairingCode = nil
            let secret = DeskBeamAuth.randomHex(bytes: 32)
            if client.name.isEmpty { client.name = client.id }
            paired.removeAll { $0.clientId == client.id }
            paired.append(PairedClient(clientId: client.id, clientName: client.name, sharedSecret: secret))
            save()
            emit(.pairedClientsChanged(paired))
            emit(.paired)
            reply["type"] = "pair_ok"
            reply["sharedSecret"] = secret
        } else {
            // Forgotten since the handshake.
            guard let index = paired.firstIndex(where: { $0.clientId == client.id }) else { return drop(connection) }
            if !reported.isEmpty, paired[index].clientName != reported {
                paired[index].clientName = reported
                save()
                emit(.pairedClientsChanged(paired))
            }
            client.name = paired[index].clientName
        }
        connection.role = .control
        connection.client = client
        send(reply, on: connection)
        promote(connection)
    }

    private func handleControl(_ type: String, _ message: [String: Any], on connection: Connection) {
        if type == "ping" {
            send(["type": "pong", "ts": message["ts"] ?? 0], on: connection)
            return
        }
        switch type {
        case "display_info":
            connection.client?.width = Self.int(message["width"]) ?? connection.client?.width ?? 0
            connection.client?.height = Self.int(message["height"]) ?? connection.client?.height ?? 0
            if control === connection, let client = connection.client { emit(.controlConnected(client)) }
            emitClients()
        case "host_info":
            connection.client?.allowsOpenPC = message["available"] as? Bool ?? false
            connection.client?.secureDesktop = message["secureDesktop"] as? Bool ?? false
            if control === connection, let client = connection.client { emit(.controlConnected(client)) }
            emitClients()
        case "pc_error":
            // Named, so a late refusal cannot end the session after it.
            guard control === connection, let token = pcToken,
                  DeskBeamAuth.constantTimeEquals(message["sessionToken"] as? String ?? "", token) else { return }
            finishPC(notifyPeer: false, reason: message["reason"] as? String ?? "internal")
        case "pc_stop":
            if control === connection { finishPC(notifyPeer: false, reason: nil) }
        case "viewer_closed":
            if control === connection { emit(.viewerClosed) }
        case "clipboard":
            // Any connected PC; oversized text is dropped, not truncated.
            guard connection.client?.isTV == false, let text = message["text"] as? String,
                  !text.isEmpty, text.utf8.count <= DeskBeamClipboard.maxBytes else { return }
            emit(.clipboardReceived(text))
        default:
            break
        }
    }

    /// A device's newest connection wins: one that reconnected after sleep
    /// should not wait out its own stale socket. Other devices stay.
    private func promote(_ connection: Connection) {
        let old = controls.updateValue(connection, forKey: connection.clientId)
        if let old, old !== connection {
            if control === old {
                // In place first, so that dropping the old one — whose
                // sessions go with it — does not read as the device being gone.
                control = connection
                finishPC(notifyPeer: true, reason: nil)
                target(connection)
                // DeskBeam on the TV drops its picture along with the old
                // control connection: a share to it is over.
                if sessionToken != nil, connection.client?.isTV == true { emit(.viewerClosed) }
            }
            drop(old)
        }
        // A TV is connected only while someone has DeskBeam open on it:
        // that is where they want the picture. A PC always is.
        if control == nil || (connection.client?.isTV == true && !inSession) { target(connection) }
        emitClients()
    }

    private var inSession: Bool { reserved != nil || sessionToken != nil || pcToken != nil }

    private func target(_ connection: Connection) {
        control = connection
        if let client = connection.client { emit(.controlConnected(client)) }
    }

    private func emitClients() {
        emit(.clientsChanged(controls.values.compactMap(\.client).sorted { ($0.name, $0.id) < ($1.name, $1.id) }))
    }

    /// A share to this device is coming; `beginSession` or `endSession`
    /// follows.
    func reserve(_ clientId: String) {
        queue.async {
            guard !self.inSession, let connection = self.controls[clientId] else { return }
            if connection !== self.control { self.target(connection) }
            self.reserved = clientId
        }
    }

    /// The user's pick among the connected devices; not during a session.
    func setTarget(_ clientId: String) {
        queue.async {
            guard !self.inSession, let connection = self.controls[clientId], connection !== self.control else { return }
            self.target(connection)
        }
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

    // MARK: - Open PC

    private func ownsPCSession(_ message: [String: Any]) -> Bool {
        guard let pcToken else { return false }
        return DeskBeamAuth.constantTimeEquals(message["sessionToken"] as? String ?? "", pcToken)
    }

    private func helloPCVideo(_ message: [String: Any], on connection: Connection) {
        guard ownsPCSession(message), pcVideo == nil else { return drop(connection) }
        connection.role = .pcVideo
        pcVideo = connection
    }

    private func helloPCAudio(_ message: [String: Any], on connection: Connection) {
        guard ownsPCSession(message) else { return drop(connection) }
        connection.role = .pcAudio
        if let old = pcAudio, old !== connection { drop(old) }
        pcAudio = connection
    }

    func beginPC(token: String, fps: Int, audio: Bool) {
        queue.async {
            guard let control = self.control else { return }
            self.pcToken = token
            self.pcConfig = nil
            self.send([
                "type": "pc_start",
                "sessionToken": token,
                "wsPort": Int(self.listener?.port?.rawValue ?? Self.preferredPort),
                "codecs": ["hevc", "h264"],
                "fps": fps,
                "audio": audio,
                "monitor": NSNull(), // the PC's own choice; switched from the window
            ], on: control)
        }
    }

    /// Input, options and requests for the PC being viewed (protocol §6.2).
    func sendToPC(_ message: [String: Any]) {
        queue.async {
            guard let pcVideo = self.pcVideo else { return }
            self.send(message, on: pcVideo)
        }
    }

    /// `then` runs on the server's queue once no more media can arrive.
    func endPC(then: @escaping () -> Void) {
        queue.async {
            self.finishPC(notifyPeer: true, reason: nil)
            then()
        }
    }

    private func finishPC(notifyPeer: Bool, reason: String?) {
        guard let token = pcToken else { return }
        pcToken = nil
        pcConfig = nil
        if notifyPeer, let control { send(["type": "pc_stop"], on: control) }
        if let pcVideo { drop(pcVideo) }
        if let pcAudio { drop(pcAudio) }
        emit(.pcEnded(token: token, reason: reason))
    }

    // MARK: - Pairing

    private var pairingIsActive: Bool { pairingCode != nil && Date() < pairingExpiresAt }

    /// A fresh code, valid for five minutes or one successful pair.
    func beginPairing() -> (code: String, expiresAt: Date) {
        queue.sync {
            let code = DeskBeamPairingCode.random()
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
            // Media sockets first: they outlive nothing they authenticated.
            for connection in self.connections.values where connection.clientId == clientId { self.drop(connection) }
        }
    }

    // MARK: - Streaming

    /// With the device `reserve` named, or — it left meanwhile — nobody.
    ///
    /// `audio` and `control` land on this queue before `stream_start` goes
    /// out, so input that follows it is never refused for a stale switch.
    func beginSession(token: String, width: Int, height: Int, mode: Mode, codec: String, fps: Int, audio: Bool, control: Bool) {
        queue.async {
            guard self.reserved != nil, self.reserved == self.control?.clientId else { return }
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

    /// Text copied on this Mac, to every connected PC (protocol §8). Never
    /// to a TV, which has no use for it.
    func sendClipboard(_ text: String) {
        guard text.utf8.count <= DeskBeamClipboard.maxBytes else { return }
        queue.async {
            for connection in self.controls.values where connection.client?.isTV == false {
                self.send(["type": "clipboard", "text": text], on: connection)
            }
        }
    }

    func endSession(notifyPeer: Bool) {
        queue.async {
            self.sessionToken = nil
            self.reserved = nil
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
            // Sealed last: a sealed message that is not sent breaks the
            // counters.
            self.transmit(frame, as: .media, on: video, completion: .contentProcessed { [weak self, weak video] _ in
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
    /// a gap.
    func sendAudio(_ packet: Data) {
        queue.async {
            guard self.audioEnabled, let audio = self.audio, audio.audioInFlight < Self.maxAudioInFlight else { return }
            audio.audioInFlight += 1
            self.transmit(packet, as: .media, on: audio, completion: .contentProcessed { [weak audio] _ in
                audio?.audioInFlight -= 1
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
        transmit(data, as: .json, on: connection, completion: .idempotent)
    }

    /// The only way out once a connection is open: sealed here, on the
    /// queue, right before it is sent.
    private func transmit(_ data: Data, as kind: DeskBeamSecureChannel.Kind, on connection: Connection, completion: NWConnection.SendCompletion) {
        guard let sealed = try? connection.channel?.seal(kind, data) else {
            NSLog("Cyclop: DeskBeam could not seal %ld bytes, dropping the connection", data.count)
            // Not from under the caller, which may still be using it.
            queue.async { self.drop(connection) }
            return
        }
        let context = NWConnection.ContentContext(identifier: "sealed", metadata: [NWProtocolWebSocket.Metadata(opcode: .binary)])
        connection.nw.send(content: sealed, contentContext: context, isComplete: true, completion: completion)
    }

    /// The opening only (protocol §1.1).
    private func sendClear(_ object: [String: Any], on connection: Connection, thenClose: Bool = false) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        let context = NWConnection.ContentContext(identifier: "opening", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.nw.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self, weak connection] _ in
            guard thenClose, let self, let connection else { return }
            self.drop(connection)
        })
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
    }

    fileprivate static func int(_ value: Any?) -> Int? {
        (value as? NSNumber)?.intValue
    }

    // MARK: - Persistence

    private struct Stored: Codable {
        var deviceId: String
        var clients: [PairedClient]
    }

    /// A file of its own since protocol v3: v2's secrets went over the
    /// network in clear and must not be accepted again. Only this Mac's id
    /// is taken over from the old one.
    private static let url = Support.file("deskbeam-v3.json")
    private static let v2URL = Support.file("deskbeam.json")

    private static func load() -> Stored? {
        func read(_ url: URL) -> Stored? {
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }
        }
        return read(url) ?? read(v2URL).map { Stored(deviceId: $0.deviceId, clients: []) }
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
