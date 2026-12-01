import Foundation

/// Reads what Antigravity already keeps on disk so its quotas can be asked
/// from Google while the app itself is closed.
public enum AntigravityCredentials {
    /// The refresh token inside `antigravityUnifiedStateSync.oauthToken`: a
    /// base64 protobuf holding a base64 protobuf whose field 3 is the token.
    /// Walks every nested message and base64 string rather than trusting the
    /// exact field path, which is Antigravity's to change.
    public static func refreshToken(inStoredValue value: String) -> String? {
        guard let data = Data(base64Encoded: value) else { return nil }
        return refreshToken(in: [UInt8](data), depth: 0)
    }

    private static func refreshToken(in bytes: [UInt8], depth: Int) -> String? {
        guard depth < 6 else { return nil }
        var i = 0
        func varint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while i < bytes.count, shift < 64 {
                let byte = bytes[i]
                i += 1
                result |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return result }
                shift += 7
            }
            return nil
        }
        while i < bytes.count {
            guard let key = varint() else { return nil }
            switch key & 7 {
            case 0: guard varint() != nil else { return nil }
            case 1: i += 8
            case 5: i += 4
            case 2:
                guard let length = varint(), length <= UInt64(bytes.count - i) else { return nil }
                let value = Array(bytes[i..<i + Int(length)])
                i += Int(length)
                if value.starts(with: Array("1//".utf8)), value.allSatisfy(isTokenByte) {
                    return String(decoding: value, as: UTF8.self)
                }
                if let decoded = Data(base64Encoded: String(decoding: value, as: UTF8.self)),
                   let token = refreshToken(in: [UInt8](decoded), depth: depth + 1) {
                    return token
                }
                if let token = refreshToken(in: value, depth: depth + 1) { return token }
            default: return nil
            }
            guard i <= bytes.count else { return nil }
        }
        return nil
    }

    private static func isTokenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"),
             UInt8(ascii: "."), UInt8(ascii: "/"):
            return true
        default:
            return false
        }
    }

    /// Google OAuth client IDs and installed-app secrets embedded in the
    /// language server binary. Which secret belongs to which ID is not
    /// recorded anywhere, so callers try the pairs until Google accepts one.
    public static func oauthClients(in binary: Data) -> (ids: [String], secrets: [String]) {
        let idSuffix = Array(".apps.googleusercontent.com".utf8)
        let secretPrefix = Array("GOCSPX-".utf8)
        var ids: [String] = []
        var secrets: [String] = []
        binary.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            for match in occurrences(of: idSuffix, in: bytes) {
                // `<digits>-<32 lowercase alphanumerics>`, read backwards so
                // whatever string Go packed right before it is left out.
                let dash = match - 33
                guard dash > 0, bytes[dash] == UInt8(ascii: "-"),
                      bytes[dash + 1..<match].allSatisfy(isLowerAlphanumeric) else { continue }
                var start = dash
                while start > 0, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[start - 1]) { start -= 1 }
                guard start < dash else { continue }
                let id = String(decoding: bytes[start..<match], as: UTF8.self) + ".apps.googleusercontent.com"
                if !ids.contains(id) { ids.append(id) }
            }
            for match in occurrences(of: secretPrefix, in: bytes) {
                // Go packs strings back to back, so take exactly the 28
                // characters a GOCSPX secret has, not everything that follows.
                let end = match + secretPrefix.count + 28
                guard end <= bytes.count,
                      bytes[match + secretPrefix.count..<end].allSatisfy(isSecretByte) else { continue }
                let secret = String(decoding: bytes[match..<end], as: UTF8.self)
                if !secrets.contains(secret) { secrets.append(secret) }
            }
        }
        return (ids, secrets)
    }

    private static func occurrences(of needle: [UInt8], in bytes: UnsafeBufferPointer<UInt8>) -> [Int] {
        guard let base = bytes.baseAddress, bytes.count >= needle.count else { return [] }
        var found: [Int] = []
        var offset = 0
        while offset <= bytes.count - needle.count,
              let hit = memmem(base + offset, bytes.count - offset, needle, needle.count) {
            let index = base.distance(to: hit.assumingMemoryBound(to: UInt8.self))
            found.append(index)
            offset = index + needle.count
        }
        return found
    }

    private static func isLowerAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isSecretByte(_ byte: UInt8) -> Bool {
        isTokenByte(byte) && byte != UInt8(ascii: ".") && byte != UInt8(ascii: "/")
    }
}
