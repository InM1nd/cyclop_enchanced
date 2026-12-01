import CyclopLogic
import Darwin
import Foundation

@MainActor
final class AntigravityUsageStore: ObservableObject {
    enum Status {
        case loading
        case notRunning
        case unavailable
        case ready(AntigravityQuota)
    }

    @Published private(set) var status = Status.loading

    private var isFetching = false
    private var lastFetch: Date?

    func reload(force: Bool = false) {
        guard !isFetching else { return }
        if !force, let lastFetch, Date.now.timeIntervalSince(lastFetch) < 60 { return }
        isFetching = true
        lastFetch = .now
        Task {
            status = await Task.detached(priority: .utility) {
                await AntigravityQuotaClient.fetch()
            }.value
            isFetching = false
        }
    }
}

private enum AntigravityQuotaClient {
    private struct Daemon: Decodable {
        let pid: Int32
        let httpPort: UInt16
        let csrfToken: String

        var isDesktopDaemon: Bool {
            guard pid > 0 else { return false }
            var path = [CChar](repeating: 0, count: 4096)
            let size = path.count
            guard proc_pidpath(pid, &path, UInt32(size)) > 0 else { return false }
            return String(cString: path).hasSuffix("/Antigravity.app/Contents/Resources/bin/language_server")
        }

        var ownsPort: Bool {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
            process.arguments = ["-nP", "-a", "-p", String(pid), "-iTCP", "-sTCP:LISTEN", "-Fn"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return process.terminationStatus == 0 &&
                String(decoding: data, as: UTF8.self).split(separator: "\n").contains("n127.0.0.1:\(httpPort)")
        }
    }

    static func fetch() async -> AntigravityUsageStore.Status {
        let files = FileManager.default
        let directory = files.homeDirectoryForCurrentUser.appending(path: ".gemini/antigravity/daemon")
        let descriptors = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var foundDesktopDaemon = false

        for file in descriptors where file.lastPathComponent.hasPrefix("hub_") && file.pathExtension == "json" {
            guard let attributes = try? files.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  attributes[.ownerAccountID] as? UInt32 == getuid(),
                  let size = attributes[.size] as? Int, (1...8192).contains(size),
                  let data = try? Data(contentsOf: file),
                  let daemon = try? JSONDecoder().decode(Daemon.self, from: data),
                  daemon.isDesktopDaemon else { continue }
            foundDesktopDaemon = true
            guard daemon.httpPort > 0, !daemon.csrfToken.isEmpty, daemon.ownsPort else { continue }
            if let quota = try? await fetch(from: daemon), !quota.groups.isEmpty {
                return .ready(quota)
            }
        }

        return foundDesktopDaemon ? .unavailable : .notRunning
    }

    private static func fetch(from daemon: Daemon) async throws -> AntigravityQuota {
        let endpoint = "exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary"
        let url = URL(string: "http://127.0.0.1:\(daemon.httpPort)/\(endpoint)")!
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(daemon.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 5
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 0, "HTTPSEnable": 0, "SOCKSEnable": 0,
            "ProxyAutoConfigEnable": 0, "ProxyAutoDiscoveryEnable": 0,
        ]
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: NoRedirect())
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(AntigravityQuota.self, from: data)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
