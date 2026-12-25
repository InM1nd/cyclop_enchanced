import CryptoKit
import Foundation

/// DeskBeam's secure transport (protocol v3, section 1):
/// `Noise_NNpsk0_25519_ChaChaPoly_SHA256` on CryptoKit's primitives, checked
/// against the reference vectors in PROTOCOL.md. Both ends prove they hold
/// the pre-shared key — the pairing secret, or the pairing code once — so
/// the PC knows it talks to this Mac and not only the other way round.
public enum DeskBeamSecureError: Error {
    case malformed, tooLarge, decryption
}

/// One direction of the transport. The counter is implicit on the wire: what
/// is sealed must be sent, in that order, or the peer drops the connection.
public struct DeskBeamCipher {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(key: Data) { self.key = SymmetricKey(data: key) }

    private mutating func nextNonce() throws -> ChaChaPoly.Nonce {
        // 2^64-1 is reserved by Noise; at a million messages a second it is
        // half a million years away.
        guard counter < .max else { throw DeskBeamSecureError.malformed }
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.littleEndian) { bytes.append(contentsOf: $0) }
        counter += 1
        return try ChaChaPoly.Nonce(data: bytes)
    }

    mutating func encrypt(_ plaintext: Data, ad: Data = Data()) throws -> Data {
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: nextNonce(), authenticating: ad)
        return box.ciphertext + box.tag
    }

    mutating func decrypt(_ message: Data, ad: Data = Data()) throws -> Data {
        guard message.count >= DeskBeamSecureChannel.tagSize else { throw DeskBeamSecureError.malformed }
        do {
            let box = try ChaChaPoly.SealedBox(
                nonce: nextNonce(),
                ciphertext: message.dropLast(DeskBeamSecureChannel.tagSize),
                tag: message.suffix(DeskBeamSecureChannel.tagSize)
            )
            return try ChaChaPoly.open(box, using: key, authenticating: ad)
        } catch {
            throw DeskBeamSecureError.decryption
        }
    }
}

/// Messages after the opening: kind, length, payload, cut into Noise's
/// 65535-byte transport messages and carried in one WebSocket frame.
public struct DeskBeamSecureChannel {
    public enum Kind: UInt8 { case json = 0, media = 1 }

    static let tagSize = 16
    static let maxChunk = 65535
    static let maxPlainChunk = maxChunk - tagSize
    static let headerSize = 5
    /// Plaintext, header included.
    public static let maxMessage = 16 << 20
    /// The same on the wire: for the socket's own limit.
    public static let maxWireMessage = maxMessage + (maxMessage / maxPlainChunk + 1) * tagSize

    private var sending: DeskBeamCipher
    private var receiving: DeskBeamCipher

    init(sending: DeskBeamCipher, receiving: DeskBeamCipher) {
        self.sending = sending
        self.receiving = receiving
    }

    public mutating func seal(_ kind: Kind, _ payload: Data) throws -> Data {
        guard payload.count <= Self.maxMessage - Self.headerSize else { throw DeskBeamSecureError.tooLarge }
        var plain = Data(capacity: Self.headerSize + payload.count)
        plain.append(kind.rawValue)
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { plain.append(contentsOf: $0) }
        plain.append(payload)
        var out = Data(capacity: plain.count + (plain.count / Self.maxPlainChunk + 1) * Self.tagSize)
        var index = 0
        while index < plain.count {
            let end = min(index + Self.maxPlainChunk, plain.count)
            out.append(try sending.encrypt(plain[index..<end]))
            index = end
        }
        return out
    }

    public mutating func open(_ message: Data) throws -> (kind: Kind, payload: Data) {
        guard message.count <= Self.maxWireMessage else { throw DeskBeamSecureError.tooLarge }
        var plain = Data(capacity: message.count)
        var index = message.startIndex
        while index < message.endIndex {
            let end = min(index + Self.maxChunk, message.endIndex)
            plain.append(try receiving.decrypt(message[index..<end]))
            index = end
        }
        // The length is inside the encryption: a frame cut at a chunk
        // boundary decrypts fine and is still refused here.
        guard plain.count >= Self.headerSize, let kind = Kind(rawValue: plain[0]) else { throw DeskBeamSecureError.malformed }
        let length = plain[1...4].reduce(0) { $0 << 8 | Int($1) }
        guard length == plain.count - Self.headerSize else { throw DeskBeamSecureError.malformed }
        return (kind, Data(plain.dropFirst(Self.headerSize)))
    }
}

/// The two-message handshake. The Mac only ever responds; the initiator is
/// here for the check program, which plays both sides.
public struct DeskBeamHandshake {
    private var ck: Data
    private var h: Data
    private var cipher = DeskBeamCipher(key: Data(count: 32))
    private let ephemeral: Curve25519.KeyAgreement.PrivateKey

    public static func prologue(deviceId: String, clientId: String, pairing: Bool) -> Data {
        Data("DeskBeam/3|\(deviceId)|\(clientId)|\(pairing ? 1 : 0)".utf8)
    }

    /// `ephemeral` is fixed by the test vectors only.
    public init(prologue: Data, psk: Data, ephemeral: Curve25519.KeyAgreement.PrivateKey = .init()) {
        h = Data(SHA256.hash(data: Data("Noise_NNpsk0_25519_ChaChaPoly_SHA256".utf8)))
        ck = h
        self.ephemeral = ephemeral
        mixHash(prologue)
        // Token `psk`, first in the first message for both sides.
        let keys = derive(psk, 3)
        ck = keys[0]
        mixHash(keys[1])
        cipher = DeskBeamCipher(key: keys[2])
    }

    public var handshakeHash: Data { h }

    private mutating func mixHash(_ data: Data) { h = Data(SHA256.hash(data: h + data)) }

    private func derive(_ input: Data, _ count: Int) -> [Data] {
        let okm = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: input), salt: ck, info: Data(), outputByteCount: 32 * count
        ).withUnsafeBytes { Data($0) }
        return (0..<count).map { Data(okm[($0 * 32)..<(($0 + 1) * 32)]) }
    }

    private mutating func mixKey(_ input: Data) {
        let keys = derive(input, 2)
        ck = keys[0]
        cipher = DeskBeamCipher(key: keys[1])
    }

    private mutating func mixEphemeral(_ key: Data) {
        mixHash(key)
        mixKey(key) // what the psk modes add to token `e`
    }

    private mutating func mixDH(with peer: Data) throws {
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: peer))
        mixKey(secret.withUnsafeBytes { Data($0) })
    }

    /// `e` and the tag over the empty payload.
    private mutating func finishMessage() throws -> Data {
        let tag = try cipher.encrypt(Data(), ad: h)
        mixHash(tag)
        return tag
    }

    private mutating func checkTag(_ tag: Data) throws {
        guard try cipher.decrypt(tag, ad: h).isEmpty else { throw DeskBeamSecureError.malformed }
        mixHash(tag)
    }

    private static func split(_ message: Data) throws -> (key: Data, tag: Data) {
        guard message.count == 48 else { throw DeskBeamSecureError.malformed }
        return (Data(message.prefix(32)), Data(message.suffix(16)))
    }

    /// Mac: message 1 in, message 2 and the open channel out. Not yet proof
    /// of a live peer — message 1 can be a replay; the first transport
    /// message that decrypts is.
    public mutating func respond(to message: Data) throws -> (reply: Data, channel: DeskBeamSecureChannel) {
        let (peer, tag) = try Self.split(message)
        mixEphemeral(peer)
        try checkTag(tag)
        let own = ephemeral.publicKey.rawRepresentation
        mixEphemeral(own)
        try mixDH(with: peer)
        let reply = own + (try finishMessage())
        let keys = derive(Data(), 2)
        return (reply, DeskBeamSecureChannel(sending: .init(key: keys[1]), receiving: .init(key: keys[0])))
    }

    public mutating func initiate() throws -> Data {
        let own = ephemeral.publicKey.rawRepresentation
        mixEphemeral(own)
        return own + (try finishMessage())
    }

    public mutating func complete(with reply: Data) throws -> DeskBeamSecureChannel {
        let (peer, tag) = try Self.split(reply)
        mixEphemeral(peer)
        try mixDH(with: peer)
        try checkTag(tag)
        let keys = derive(Data(), 2)
        return DeskBeamSecureChannel(sending: .init(key: keys[0]), receiving: .init(key: keys[1]))
    }
}

/// The code shown once to pair a PC. Twelve characters, not six digits:
/// whoever records the handshake can try codes offline, and a million of
/// them is no time at all; 30^12 is.
public enum DeskBeamPairingCode {
    /// No 0 O 1 I L U: read off one screen and typed on another.
    static let alphabet = Array("23456789ABCDEFGHJKMNPQRSTVWXYZ")
    public static let length = 12

    public static func random() -> String {
        String((0..<length).map { _ in alphabet.randomElement()! })
    }

    /// `K7QM-2XWP-D4NR`.
    public static func grouped(_ code: String) -> String {
        let characters = Array(code)
        return stride(from: 0, to: characters.count, by: 4)
            .map { String(characters[$0..<min($0 + 4, characters.count)]) }
            .joined(separator: "-")
    }

    public static func psk(_ code: String) -> Data {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
            salt: Data("DeskBeam/3 pairing".utf8), info: Data(), outputByteCount: 32
        ).withUnsafeBytes { Data($0) }
    }
}

public extension DeskBeamAuth {
    /// Strict: an even number of hex digits or nothing.
    static func unhex(_ string: String) -> Data? {
        let digits = Array(string.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var out = Data(capacity: digits.count / 2)
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let high = nibble(digits[i]), let low = nibble(digits[i + 1]) else { return nil }
            out.append(high << 4 | low)
        }
        return out
    }
}
