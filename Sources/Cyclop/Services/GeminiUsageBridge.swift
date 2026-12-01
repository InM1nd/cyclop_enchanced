import Foundation

/// Chrome Native Messaging passes the usage report over stdin. The native
/// host runs separately from the UI so Chrome can sync with Cyclop closed.
enum GeminiUsageBridge {
    private static let hostName = "com.cyclop.gemini_usage"
    // The ID comes from the public key in GeminiUsageExtension/manifest.json.
    private static let origin = "chrome-extension://bdjlhfkcopfeohepkakfffjfacopncjo/"
    private static let snapshotURL = Support.file("gemini-usage.json")
    static let didSync = Notification.Name("com.cyclop.gemini-usage.didSync")

    static func installForChrome() throws -> URL {
        guard let source = Bundle.main.url(forResource: "GeminiUsageExtension", withExtension: nil),
              let executable = Bundle.main.executableURL
        else { throw CocoaError(.fileNoSuchFile) }

        // Keep Chrome's unpacked extension path stable across app updates.
        let fm = FileManager.default
        let extensionFolder = Support.directory("GeminiUsageExtension")
        for file in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
            try Data(contentsOf: file).write(to: extensionFolder.appendingPathComponent(file.lastPathComponent), options: .atomic)
        }

        let chromeHosts = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Google/Chrome/NativeMessagingHosts", directoryHint: .isDirectory)
        try fm.createDirectory(at: chromeHosts, withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "name": hostName,
            "description": "Imports Gemini usage limits into Cyclop",
            "path": executable.path,
            "type": "stdio",
            "allowed_origins": [origin],
        ]
        try JSONSerialization.data(withJSONObject: manifest)
            .write(to: chromeHosts.appending(path: "\(hostName).json"), options: .atomic)
        return extensionFolder
    }

    static func load() -> GeminiUsageSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL),
              let snapshot = try? JSONDecoder().decode(GeminiUsageSnapshot.self, from: data),
              snapshot.report.isValid
        else { return nil }
        return snapshot
    }

    static func receive(from sender: String) {
        guard sender == origin || sender + "/" == origin else { return }
        var accepted = false
        do {
            let header = try readExactly(MemoryLayout<UInt32>.size)
            let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            if (1...4096).contains(length) {
                let report = try JSONDecoder().decode(GeminiUsageReport.self, from: readExactly(length))
                if report.isValid {
                    let snapshot = GeminiUsageSnapshot(report: report, syncedAt: .now)
                    try JSONEncoder().encode(snapshot).write(to: snapshotURL, options: .atomic)
                    accepted = true
                    DistributedNotificationCenter.default().postNotificationName(didSync, object: nil, userInfo: nil, deliverImmediately: true)
                }
            }
        } catch {
            // Chrome receives a negative acknowledgement for invalid data or a write failure.
        }
        let reply = Data((accepted ? #"{"ok":true}"# : #"{"ok":false}"#).utf8)
        var length = UInt32(reply.count)
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(reply)
        try? FileHandle.standardOutput.write(contentsOf: frame)
    }

    private static func readExactly(_ count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let chunk = try FileHandle.standardInput.read(upToCount: count - data.count), !chunk.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data.append(chunk)
        }
        return data
    }
}
