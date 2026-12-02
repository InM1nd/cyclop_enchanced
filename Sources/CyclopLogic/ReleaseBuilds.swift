import Foundation

/// Packaged builds that piled up next to newer ones: `App-1.2.0-arm64.dmg`
/// beside `App-1.3.0-arm64.dmg`. Files are grouped by their name with the
/// version taken out, and every group keeps its newest version.
public enum ReleaseBuilds {
    public static let extensions: Set<String> = ["dmg", "zip", "pkg", "ipa", "apk", "aab", "exe", "msi", "appimage", "blockmap", "xcarchive"]

    /// The names among `names` (one folder's files) that a newer version of
    /// the same build supersedes.
    public static func superseded(_ names: [String]) -> [String] {
        var groups: [String: [(name: String, version: String)]] = [:]
        for name in names {
            guard let parsed = parse(name) else { continue }
            groups[parsed.key, default: []].append((name, parsed.version))
        }
        return groups.values.filter { $0.count > 1 }.flatMap { group -> [String] in
            let newest = group.max { AppVersion.isNewer($1.version, than: $0.version) }!
            return group.filter { $0.name != newest.name }.map(\.name)
        }.sorted()
    }

    /// `Tandem-0.1.17-arm64.dmg` → key `Tandem-*-arm64.dmg`, version `0.1.17`.
    static func parse(_ name: String) -> (key: String, version: String)? {
        let lower = name.lowercased()
        guard extensions.contains(where: { lower.hasSuffix("." + $0) }) else { return nil }
        guard let match = name.range(of: #"(?<=[-_ ])v?\d+(\.\d+){1,3}(?=[-_ .])"#, options: .regularExpression) else { return nil }
        let version = AppVersion.strip(String(name[match]))
        return (name.replacingCharacters(in: match, with: "*"), version)
    }
}
