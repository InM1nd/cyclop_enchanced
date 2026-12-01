import CyclopLogic
import Darwin
import Foundation
import SQLite3

/// Antigravity's quotas: from the running app's language server when it is
/// open, otherwise straight from Google with the sign-in Antigravity keeps on
/// disk. Whatever came last is remembered, so a closed app or a dropped group
/// shows the previous numbers with their age instead of nothing.
@MainActor
final class AntigravityUsageStore: ObservableObject {
    enum Status {
        case loading
        case notSignedIn
        case unavailable
        case ready(AntigravityQuota)
    }

    @Published private(set) var status = Status.loading

    private static let cacheKey = "antigravityQuotaCache"
    private var cache: AntigravityQuota?
    private var isFetching = false
    private var lastFetch: Date?
    private var lastCloudFetch: Date?

    init() {
        cache = UserDefaults.standard.data(forKey: Self.cacheKey)
            .flatMap { try? JSONDecoder().decode(AntigravityQuota.self, from: $0) }
        if let cache, !cache.groups.isEmpty { status = .ready(cache) }
    }

    func reload(force: Bool = false) {
        guard !isFetching else { return }
        if !force, let lastFetch, Date.now.timeIntervalSince(lastFetch) < 60 { return }
        isFetching = true
        lastFetch = .now
        // The local server is free to ask every minute; Google is asked at
        // most every five, and only while the app is closed.
        let askCloud = lastCloudFetch.map { Date.now.timeIntervalSince($0) >= 300 } ?? true
        Task {
            let (outcome, askedCloud) = await Task.detached(priority: .utility) {
                await AntigravityQuotaSource.fetch(askCloud: askCloud)
            }.value
            if askedCloud { lastCloudFetch = .now }
            apply(outcome)
            isFetching = false
        }
    }

    private func apply(_ outcome: AntigravityQuotaSource.Outcome) {
        switch outcome {
        case .quota(let quota):
            let merged = quota.merged(over: cache, at: .now)
            cache = merged
            if let data = try? JSONEncoder().encode(merged) {
                UserDefaults.standard.set(data, forKey: Self.cacheKey)
            }
            status = .ready(merged)
        case .skipped:
            break
        case .notSignedIn:
            status = cache.map { $0.groups.isEmpty ? .notSignedIn : .ready($0) } ?? .notSignedIn
        case .unavailable:
            status = cache.map { $0.groups.isEmpty ? .unavailable : .ready($0) } ?? .unavailable
        }
    }
}

private enum AntigravityQuotaSource {
    enum Outcome {
        case quota(AntigravityQuota)
        case notSignedIn
        case unavailable
        case skipped
    }

    static func fetch(askCloud: Bool) async -> (Outcome, askedCloud: Bool) {
        if let quota = await AntigravityQuotaClient.fetch() { return (.quota(quota), false) }
        guard askCloud else { return (.skipped, false) }
        do {
            return (.quota(try await AntigravityCloudClient.shared.fetch()), true)
        } catch AntigravityCloudClient.Failure.notSignedIn {
            return (.notSignedIn, true)
        } catch {
            return (.unavailable, true)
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

    static func fetch() async -> AntigravityQuota? {
        let files = FileManager.default
        let directory = files.homeDirectoryForCurrentUser.appending(path: ".gemini/antigravity/daemon")
        let descriptors = (try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []

        for file in descriptors where file.lastPathComponent.hasPrefix("hub_") && file.pathExtension == "json" {
            guard let attributes = try? files.attributesOfItem(atPath: file.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  attributes[.ownerAccountID] as? UInt32 == getuid(),
                  let size = attributes[.size] as? Int, (1...8192).contains(size),
                  let data = try? Data(contentsOf: file),
                  let daemon = try? JSONDecoder().decode(Daemon.self, from: data),
                  daemon.isDesktopDaemon else { continue }
            guard daemon.httpPort > 0, !daemon.csrfToken.isEmpty, daemon.ownsPort else { continue }
            if let quota = try? await fetch(from: daemon), !quota.groups.isEmpty {
                return quota
            }
        }
        return nil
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

/// Asks Google directly, the way Antigravity's own language server does, with
/// the refresh token Antigravity stores and the OAuth client compiled into it.
/// Nothing here is written anywhere: the tokens live in memory only.
private actor AntigravityCloudClient {
    static let shared = AntigravityCloudClient()

    enum Failure: Error { case notSignedIn, unavailable }

    private static let app = URL(fileURLWithPath: "/Applications/Antigravity.app")
    /// The host the desktop app passes as `--cloud_code_endpoint`. Plain
    /// `cloudcode-pa` answers too, but with an untouched free-tier quota.
    private static let endpoint = "https://daily-cloudcode-pa.googleapis.com/v1internal:"

    private var clients: (ids: [String], secrets: [String])?
    private var client: (id: String, secret: String)?
    private var token: (value: String, expires: Date)?
    private var project: String?

    func fetch() async throws -> AntigravityQuota {
        let token = try await accessToken()
        if project == nil {
            let data = try await post("loadCodeAssist", body: ["metadata": ["ideType": "ANTIGRAVITY"]], token: token)
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            project = json?["cloudaicompanionProject"] as? String
        }
        guard let project else { throw Failure.unavailable }
        let data = try await post("retrieveUserQuotaSummary", body: ["project": project], token: token)
        guard let quota = try? JSONDecoder().decode(AntigravityQuota.self, from: data), !quota.groups.isEmpty else {
            throw Failure.unavailable
        }
        return quota
    }

    private func accessToken() async throws -> String {
        if let token, token.expires > .now.addingTimeInterval(60) { return token.value }
        // Read every time: a sign-out or another account in Antigravity
        // shows up here without restarting Cyclop.
        guard let refresh = Self.storedRefreshToken() else { throw Failure.notSignedIn }

        let pairs: [(id: String, secret: String)]
        if let client {
            pairs = [client]
        } else {
            if clients == nil { clients = Self.embeddedClients() }
            guard let clients, !clients.ids.isEmpty, !clients.secrets.isEmpty else { throw Failure.notSignedIn }
            pairs = clients.ids.flatMap { id in clients.secrets.map { (id, $0) } }
        }

        for pair in pairs {
            var form = URLComponents()
            form.queryItems = [
                URLQueryItem(name: "client_id", value: pair.id),
                URLQueryItem(name: "client_secret", value: pair.secret),
                URLQueryItem(name: "refresh_token", value: refresh),
                URLQueryItem(name: "grant_type", value: "refresh_token"),
            ]
            var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, timeoutInterval: 10)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data((form.percentEncodedQuery ?? "").utf8)
            guard let (data, response) = try? await URLSession.shared.data(for: request) else { throw Failure.unavailable }
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            if (response as? HTTPURLResponse)?.statusCode == 200, let value = json?["access_token"] as? String {
                let lifetime = json?["expires_in"] as? Double ?? 3600
                client = pair
                token = (value, .now.addingTimeInterval(lifetime))
                return value
            }
            // Signed out or revoked in Antigravity; any other answer means
            // this ID and secret don't belong together — try the next pair.
            if json?["error"] as? String == "invalid_grant" { throw Failure.notSignedIn }
        }
        // An Antigravity update may have changed its client: rescan next time.
        client = nil
        clients = nil
        throw Failure.unavailable
    }

    private func post(_ method: String, body: [String: Any], token: String) async throws -> Data {
        var request = URLRequest(url: URL(string: Self.endpoint + method)!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        // Without an Antigravity user agent the endpoint answers 403.
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { throw Failure.unavailable }
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 401 { self.token = nil }
        guard status == 200 else { throw Failure.unavailable }
        return data
    }

    private static var userAgent: String {
        let version = Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.36.0"
        #if arch(arm64)
        return "antigravity/\(version) darwin/arm64"
        #else
        return "antigravity/\(version) darwin/amd64"
        #endif
    }

    private static func embeddedClients() -> (ids: [String], secrets: [String])? {
        let binary = app.appending(path: "Contents/Resources/bin/language_server")
        guard let data = try? Data(contentsOf: binary, options: .alwaysMapped) else { return nil }
        return AntigravityCredentials.oauthClients(in: data)
    }

    private static func storedRefreshToken() -> String? {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/Antigravity/User/globalStorage/state.vscdb").path
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 1000)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let query = "SELECT value FROM ItemTable WHERE key = 'antigravityUnifiedStateSync.oauthToken'"
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let text = sqlite3_column_text(statement, 0) else { return nil }
        return AntigravityCredentials.refreshToken(inStoredValue: String(cString: text))
    }
}
