import AppKit
import CyclopLogic
import Foundation
import os
import UserNotifications

/// One line item on the Clean tab: a fixed, hand-picked cache location, how
/// to size it, and how to remove it. Kept data-driven so a new target is one
/// array entry, not a new code path through the store or the pane.
struct CleanupTarget: Identifiable {
    enum Kind {
        /// Empty everything inside a folder; the folder itself stays.
        case wholeFolderContents
        /// Delete one exact file.
        case exactFile
        /// Delete each directory `resolve()` returns, whole — used for the
        /// allow-listed cache-folder scan, where the resolver itself finds
        /// the leaves and this just removes them.
        case exactDirectories
        /// Run a Process command; nothing to size ahead of time.
        case shellCommand(executable: String, arguments: [String])
        /// VACUUM a sqlite database in place via the `sqlite3` CLI.
        case sqliteVacuum
        /// Move each directory `resolve()` returns to the Trash, logged so
        /// it can be put back — for things that are not caches.
        case trashDirectories
    }

    /// Safe targets are rebuilt by their apps and come pre-checked. Review
    /// targets hold something a person might still want and start off.
    enum Safety { case safe, review }

    let id: String
    let title: String
    let description: String
    let kind: Kind
    let safety: Safety
    var defaultOn: Bool { safety == .safe }
    /// Cheap check — PATH lookups, file existence, one quick process launch.
    /// False hides the row entirely (e.g. pnpm not installed).
    let isAvailable: () -> Bool
    /// A reason to show in place of the toggle when the row is visible but
    /// the action itself is currently blocked (e.g. Cursor is running).
    let isBlocked: () -> String?
    /// Paths this target acts on. Unused for `.shellCommand`.
    let resolve: () -> [URL]
    /// Builds the row's own description from what the scan found, for a
    /// target whose description depends on it (the old projects).
    var describe: (([URL]) -> String)? = nil
}

/// Something Clean Now moved to the Trash, kept until the Trash is emptied
/// so it can be put back where it was.
struct RemovedItem: Codable, Identifiable {
    let id: UUID
    let title: String
    let original: String
    let trashed: String
    let size: Int64
    let date: Date
}

/// Runtime state for one target — the static definition plus what scanning
/// found and whether the user has it checked.
struct CleanupItemState: Identifiable {
    var id: String { target.id }
    let target: CleanupTarget
    var isEnabled: Bool
    /// Bytes it would reclaim, or nil when unsizable ahead of time
    /// (`.shellCommand` targets — the row shows "–" instead).
    var size: Int64?
    var blockedReason: String?
    /// What the scan resolved, so Clean Now acts on exactly the paths the
    /// row showed rather than re-running a search that may differ.
    var resolved: [URL] = []
    var description: String
}

/// Scans the fixed cleanup targets, lets the user pick which to run, and
/// deletes only those — the Clean tab's backing store.
@MainActor
final class CleanupStore: ObservableObject {
    @Published private(set) var items: [CleanupItemState] = []
    @Published private(set) var isScanning = false
    @Published private(set) var isCleaning = false
    @Published private(set) var lastFreed: Int64?
    @Published private(set) var fullDiskAccessOK = true
    /// Moved to the Trash by the last Clean Now; the Trash still holds it.
    @Published private(set) var lastTrashed: Int64?
    @Published private(set) var removed: [RemovedItem] = []

    private nonisolated static let removedURL = Support.file("cleanup-removed.json")
    private static let lowSpaceKey = "cleanup.lowSpaceNotified"
    private var diskTimer: Timer?

    private static let flippedKey = "cleanup.flippedTargets"
    /// Ids whose on/off state differs from `target.defaultOn` — only the
    /// exceptions are stored, since most targets keep their default forever.
    private var flipped: Set<String>

    init() {
        flipped = Set(UserDefaults.standard.stringArray(forKey: Self.flippedKey) ?? [])
        removed = Self.loadRemoved()
        watchDiskSpace()
    }

    // MARK: - Low disk space

    /// Checked every 15 minutes whatever tab is open; `LowDiskSpace` keeps
    /// it to one notice per dip below the line.
    private func watchDiskSpace() {
        let timer = Timer(timeInterval: 15 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkDiskSpace() }
        }
        RunLoop.main.add(timer, forMode: .common)
        diskTimer = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.checkDiskSpace() }
    }

    private func checkDiskSpace() {
        let values = try? Self.home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage,
              let capacity = values?.volumeTotalCapacity else { return }
        let defaults = UserDefaults.standard
        let result = LowDiskSpace.check(free: free, capacity: Int64(capacity), notified: defaults.bool(forKey: Self.lowSpaceKey))
        defaults.set(result.notified, forKey: Self.lowSpaceKey)
        guard result.notify else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Cyclop"
            content.body = localized("Low disk space: %@ free. Open Cyclop → Memory to clean up.", ByteCountFormatter.string(fromByteCount: free, countStyle: .file))
            center.add(UNNotificationRequest(identifier: "cleanup.lowSpace", content: content, trigger: nil))
        }
    }

    // MARK: - Put back

    private nonisolated static func loadRemoved() -> [RemovedItem] {
        guard let data = try? Data(contentsOf: removedURL),
              let items = try? JSONDecoder().decode([RemovedItem].self, from: data) else { return [] }
        // Whatever left the Trash since cannot come back.
        return items.filter { FileManager.default.fileExists(atPath: $0.trashed) }
    }

    private func saveRemoved() {
        if removed.isEmpty {
            try? FileManager.default.removeItem(at: Self.removedURL)
        } else if let data = try? JSONEncoder().encode(removed) {
            try? data.write(to: Self.removedURL, options: .atomic)
        }
    }

    func putBack(_ item: RemovedItem) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: item.trashed), !fm.fileExists(atPath: item.original) else {
            removed.removeAll { $0.id == item.id }
            saveRemoved()
            return
        }
        guard (try? fm.moveItem(atPath: item.trashed, toPath: item.original)) != nil else { return }
        removed.removeAll { $0.id == item.id }
        saveRemoved()
        scan()
    }

    var totalReclaimable: Int64 {
        items.filter { $0.isEnabled && $0.blockedReason == nil }.reduce(0) { $0 + ($1.size ?? 0) }
    }

    func isEnabled(_ target: CleanupTarget) -> Bool {
        flipped.contains(target.id) ? !target.defaultOn : target.defaultOn
    }

    func setEnabled(_ id: String, _ on: Bool) {
        guard let index = items.firstIndex(where: { $0.target.id == id }) else { return }
        let target = items[index].target
        if on == target.defaultOn {
            flipped.remove(id)
        } else {
            flipped.insert(id)
        }
        UserDefaults.standard.set(Array(flipped).sorted(), forKey: Self.flippedKey)
        items[index].isEnabled = on
    }

    func openFullDiskAccessSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    func scan() {
        guard !isScanning, !isCleaning else { return }
        Task { await performScan() }
    }

    /// A harmless probe: reading the user's own Caches folder needs Full
    /// Disk Access on some systems and never does on others, but either way
    /// it is the cheapest stand-in for "can Clean Now actually delete
    /// anything", asked before the button is pressed rather than after.
    /// Run off the main thread — same reasoning `SettingsPane.refreshUsage`
    /// gives for not walking a folder on the thread the panel lives on.
    private nonisolated static func probeFullDiskAccess() -> Bool {
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        return (try? FileManager.default.contentsOfDirectory(atPath: caches.path)) != nil
    }

    private func performScan() async {
        isScanning = true
        // A fresh scan means "back to browsing", not "just finished" — the
        // freed-space banner is a one-time confirmation, not a sticky state.
        lastFreed = nil
        lastTrashed = nil
        removed = Self.loadRemoved()
        let built = Self.allTargets
        // Every target sizes at once: the slowest one (old node_modules,
        // millions of small files) sets the wait instead of the sum.
        let results = await withTaskGroup(of: (Int, Bool, [URL], Int64?).self) { group in
            for (index, target) in built.enumerated() {
                group.addTask(priority: .utility) {
                    guard target.isAvailable() else { return (index, false, [], nil) }
                    let resolved = target.resolve()
                    return (index, true, resolved, Self.computeSize(for: target, resolved: resolved))
                }
            }
            var all: [Int: (Bool, [URL], Int64?)] = [:]
            for await (index, available, resolved, size) in group { all[index] = (available, resolved, size) }
            return all
        }
        var next: [CleanupItemState] = []
        for (index, target) in built.enumerated() {
            guard let found = results[index], found.0 else { continue }
            // A search that found nothing is not worth a row.
            if case .trashDirectories = target.kind, found.1.isEmpty { continue }
            next.append(CleanupItemState(
                target: target,
                isEnabled: isEnabled(target),
                size: found.2,
                blockedReason: target.isBlocked(),
                resolved: found.1,
                description: target.describe?(found.1) ?? target.description
            ))
        }
        items = next
        fullDiskAccessOK = await Task.detached(priority: .utility) { Self.probeFullDiskAccess() }.value
        isScanning = false
    }

    func cleanNow() async {
        guard !isCleaning, !isScanning else { return }
        isCleaning = true
        // Projects go to the Trash before an emptied Trash takes them, and
        // both before `pnpm store prune`, which only drops packages nothing
        // links to any more — a trashed node_modules still does.
        let chosen = items.filter { $0.isEnabled && $0.blockedReason == nil }
            .sorted { Self.order($0.target) < Self.order($1.target) }
        let before = Self.availableCapacity()
        let moved = await Task.detached(priority: .utility) { () -> [RemovedItem] in
            chosen.flatMap { Self.perform($0.target, resolved: $0.resolved) }
        }.value
        let after = Self.availableCapacity()
        removed = (moved + removed).filter { FileManager.default.fileExists(atPath: $0.trashed) }
        saveRemoved()
        isCleaning = false
        // Rescan first so the list reflects what is actually left on disk,
        // then stamp the totals — otherwise the rescan would wipe them.
        await performScan()
        lastFreed = max(0, after - before)
        let trashed = moved.reduce(0) { $0 + $1.size }
        lastTrashed = trashed > 0 ? trashed : nil
    }

    private nonisolated static func order(_ target: CleanupTarget) -> Int {
        if case .trashDirectories = target.kind { return 0 }
        return target.id == "trash" ? 1 : 2
    }

    // MARK: - Sizing

    private nonisolated static func computeSize(for target: CleanupTarget, resolved: [URL]) -> Int64? {
        switch target.kind {
        case .wholeFolderContents:
            guard let root = resolved.first else { return nil }
            return FileManager.default.allocatedSize(of: root)
        case .exactDirectories, .trashDirectories:
            let total = OSAllocatedUnfairLock(initialState: Int64(0))
            DispatchQueue.concurrentPerform(iterations: resolved.count) { index in
                let size = FileManager.default.allocatedSize(of: resolved[index])
                total.withLock { $0 += size }
            }
            return total.withLock { $0 }
        case .exactFile, .sqliteVacuum:
            guard let file = resolved.first else { return nil }
            let values = try? file.resourceValues(forKeys: [.fileAllocatedSizeKey])
            return Int64(values?.fileAllocatedSize ?? 0)
        case .shellCommand:
            return nil
        }
    }

    private nonisolated static func availableCapacity() -> Int64 {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(values?.volumeAvailableCapacity ?? 0)
    }

    // MARK: - Cleaning

    /// Runs off the main actor — file trees and processes take as long as
    /// they take, and this is the thread the whole panel lives on.
    /// Returns what went to the Trash, for the put-back list.
    private nonisolated static func perform(_ target: CleanupTarget, resolved: [URL]) -> [RemovedItem] {
        let fm = FileManager.default
        switch target.kind {
        case .wholeFolderContents:
            guard let root = resolved.first,
                  let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            else { return [] }
            for child in children { try? fm.removeItem(at: child) }
        case .exactFile:
            guard let file = resolved.first else { return [] }
            try? fm.removeItem(at: file)
        case .exactDirectories:
            for dir in resolved { try? fm.removeItem(at: dir) }
        case .shellCommand(let executable, let arguments):
            guard !executable.isEmpty else { return [] }
            run(executable, arguments)
        case .sqliteVacuum:
            guard let file = resolved.first, let sqlite3 = which("sqlite3") else { return [] }
            run(sqlite3, [file.path, "VACUUM;"])
        case .trashDirectories:
            return resolved.compactMap { url in
                let size = fm.allocatedSize(of: url)
                var trashed: NSURL?
                guard (try? fm.trashItem(at: url, resultingItemURL: &trashed)) != nil, let trashed = trashed as URL? else { return nil }
                return RemovedItem(
                    id: UUID(),
                    title: url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent,
                    original: url.path,
                    trashed: trashed.path,
                    size: size,
                    date: Date()
                )
            }
        }
        return []
    }

    @discardableResult
    private nonisolated static func run(_ executable: String, _ arguments: [String]) -> Bool {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return false }
        task.waitUntilExit()
        return task.terminationStatus == 0
    }

    /// `which <name>` via Process/Pipe.
    private nonisolated static func which(_ name: String) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/which")
        task.arguments = [name]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0,
              let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty
        else { return nil }
        return path
    }

    // MARK: - Targets

    private nonisolated static var home: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// Exact, case-sensitive names this app will ever delete under
    /// `~/Library/Application Support` — leaves of the recursive scan below.
    /// Never a substring match: "Local Storage", "IndexedDB", and anything
    /// else merely cache-adjacent stays untouched.
    private nonisolated static let cacheDirAllowlist: Set<String> = [
        "Cache", "Cache_Data", "CachedData", "Code Cache", "GPUCache",
        "DawnWebGPUCache", "DawnGraphiteCache", "Crashpad", "CachedExtensionVSIXs",
        "crx_cache", "appcache", "BrowserCaches", "PersistentCache",
        "component_crx_cache", "CacheStorage", ".cache",
    ]

    /// Subtrees the recursive scan never even walks into, let alone deletes
    /// from — the spec's "explicitly do not touch" list. `vm_bundles` is the
    /// hard requirement (a VM disk image, not a cache; a nested `.cache` or
    /// `Cache` directory inside a guest filesystem would otherwise match the
    /// allowlist by name and get wiped). The three Cursor paths mirror the
    /// spec's own carve-out for real extension/editor state living next to
    /// the database this feature otherwise touches.
    private nonisolated static var excludedRoots: [URL] {
        [
            home.appendingPathComponent("Library/Application Support/Claude/vm_bundles", isDirectory: true),
            cursorSupportDir.appendingPathComponent("User/workspaceStorage", isDirectory: true),
            cursorSupportDir.appendingPathComponent("User/History", isDirectory: true),
            cursorSupportDir.appendingPathComponent("User/globalStorage", isDirectory: true),
        ]
    }

    private nonisolated static func findAllowlistedCacheDirs() -> [URL] {
        let root = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else { return [] }
        let excluded = excludedRoots
        var matches: [URL] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            if excluded.contains(where: { url.path == $0.path || url.path.hasPrefix($0.path + "/") }) {
                enumerator.skipDescendants()
                continue
            }
            guard cacheDirAllowlist.contains(url.lastPathComponent) else { continue }
            matches.append(url)
            // A match is a leaf: stop here rather than also collecting
            // whatever cache subfolders happen to live inside it.
            enumerator.skipDescendants()
        }
        return matches
    }

    /// Where projects usually live; walked a few levels deep, never into
    /// hidden folders, packages or another node_modules.
    private nonisolated static var projectRoots: [URL] {
        ["Documents", "Desktop", "Developer", "Projects", "projects", "code", "Code", "src", "dev"]
            .map { home.appendingPathComponent($0, isDirectory: true) }
    }

    private nonisolated static let staleAfter: TimeInterval = 30 * 86_400

    /// The newest of the files that change when someone works on a project.
    /// A folder's own date moves whenever a top-level file is added or
    /// removed; the lockfiles and the git index catch installs and commits.
    nonisolated static func lastTouched(_ project: URL) -> Date {
        let names = ["", "package.json", "pnpm-lock.yaml", "package-lock.json", "yarn.lock", "bun.lockb", ".git/index"]
        return names.compactMap { name -> Date? in
            let url = name.isEmpty ? project : project.appendingPathComponent(name)
            return try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }.max() ?? .distantPast
    }

    /// What one walk over the project folders turned up for the three
    /// project targets, so opening the tab walks the disk once, not thrice.
    struct ProjectScan: Sendable {
        var nodeModules: [URL] = []
        var buildOutput: [URL] = []
        var releaseBuilds: [URL] = []
    }

    private nonisolated static let projectScanCache = OSAllocatedUnfairLock<(at: Date, scan: ProjectScan)?>(initialState: nil)

    private nonisolated static func projectScan() -> ProjectScan {
        if let cached = projectScanCache.withLock({ $0 }), Date().timeIntervalSince(cached.at) < 20 { return cached.scan }
        let scan = walkProjects()
        projectScanCache.withLock { $0 = (Date(), scan) }
        return scan
    }

    /// Always generated, whatever the project: framework and bundler output.
    private nonisolated static let buildFolders: Set<String> = [
        ".next", ".turbo", ".nuxt", ".output", ".svelte-kit", ".parcel-cache", ".vite", ".expo", "DerivedData",
    ]
    /// Generated only in some projects; taken only when git ignores them.
    private nonisolated static let ignoredBuildFolders: Set<String> = ["dist", "build", "out", "coverage"]
    /// Where packaged builds land.
    private nonisolated static let packageFolders: Set<String> = ["release", "releases", "dist", "build", "out"]
    private nonisolated static let buildStaleAfter: TimeInterval = 14 * 86_400
    private nonisolated static let installerStaleAfter: TimeInterval = 30 * 86_400

    private nonisolated static func walkProjects() -> ProjectScan {
        let fm = FileManager.default
        let now = Date()
        var scan = ProjectScan()
        var touched: [URL: Bool] = [:]
        func stale(_ project: URL, _ age: TimeInterval) -> Bool {
            now.timeIntervalSince(lastTouched(project)) > age
        }
        for root in projectRoots {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsPackageDescendants]
            ) else { continue }
            for case let url as URL in enumerator {
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
                let name = url.lastPathComponent
                let project = url.deletingLastPathComponent()
                if name == "node_modules" {
                    enumerator.skipDescendants()
                    if stale(project, staleAfter) { scan.nodeModules.append(url) }
                    continue
                }
                if packageFolders.contains(name) {
                    scan.releaseBuilds += supersededPackages(in: url)
                }
                if isBuildOutput(url, in: project) {
                    enumerator.skipDescendants()
                    let old = touched[project] ?? stale(project, buildStaleAfter)
                    touched[project] = old
                    if old { scan.buildOutput.append(url) }
                    continue
                }
                // Hidden folders hold nothing of ours except the worktrees
                // whose builds are the most forgotten of all.
                if name.hasPrefix("."), name != ".worktrees" {
                    enumerator.skipDescendants()
                } else if enumerator.level >= 5 {
                    enumerator.skipDescendants()
                }
            }
        }
        // Installers in Downloads: older versions, and anything a month old.
        let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
        scan.releaseBuilds += supersededPackages(in: downloads)
        let installers = (try? fm.contentsOfDirectory(at: downloads, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for file in installers where ["dmg", "pkg"].contains(file.pathExtension.lowercased()) {
            let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(date) > installerStaleAfter, !scan.releaseBuilds.contains(file) {
                scan.releaseBuilds.append(file)
            }
        }
        return scan
    }

    private nonisolated static func isBuildOutput(_ url: URL, in project: URL) -> Bool {
        let name = url.lastPathComponent
        let fm = FileManager.default
        if buildFolders.contains(name) { return true }
        if name == ".build" { return fm.fileExists(atPath: project.appendingPathComponent("Package.swift").path) }
        if name == "target" { return fm.fileExists(atPath: project.appendingPathComponent("Cargo.toml").path) }
        // Only inside a repository: asking git anywhere else proves nothing,
        // and without the developer tools `/usr/bin/git` offers to install them.
        guard ignoredBuildFolders.contains(name),
              fm.fileExists(atPath: project.appendingPathComponent(".git").path) else { return false }
        return run("/usr/bin/git", ["-C", project.path, "check-ignore", "-q", name])
    }

    private nonisolated static func supersededPackages(in folder: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return ReleaseBuilds.superseded(names).map { folder.appendingPathComponent($0) }
    }

    private nonisolated static func describeOldProjects(_ found: [URL]) -> String {
        let names = found.map { $0.deletingLastPathComponent().lastPathComponent }
        return localized("Untouched 30+ days: %@ — to the Trash, can be put back", summary(names))
    }

    private nonisolated static func describeBuildOutput(_ found: [URL]) -> String {
        let names = found.map { "\($0.deletingLastPathComponent().lastPathComponent)/\($0.lastPathComponent)" }
        return localized("Projects untouched 14+ days: %@", summary(names))
    }

    private nonisolated static func describeReleaseBuilds(_ found: [URL]) -> String {
        localized("Older versions and month-old installers: %@ — newest kept", summary(found.map(\.lastPathComponent)))
    }

    private nonisolated static func summary(_ names: [String]) -> String {
        names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " +\(names.count - 3)" : "")
    }

    private nonisolated static var trashReadable: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: home.appendingPathComponent(".Trash").path)) != nil
    }

    private nonisolated static var cursorSupportDir: URL {
        home.appendingPathComponent("Library/Application Support/Cursor", isDirectory: true)
    }

    private nonisolated static var cursorRunning: Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.todesktop.230313mzl4w4u92"
        }
    }

    private nonisolated static var allTargets: [CleanupTarget] {
        let dockerSocket = home.appendingPathComponent(".docker/run/docker.sock")
        let dockerPath = which("docker")
        let npmDir = home.appendingPathComponent(".npm", isDirectory: true)
        let cacheDir = home.appendingPathComponent(".cache", isDirectory: true)
        let cursorBackup = cursorSupportDir.appendingPathComponent("User/globalStorage/state.vscdb.backup")
        let cursorDB = cursorSupportDir.appendingPathComponent("User/globalStorage/state.vscdb")
        let logs = home.appendingPathComponent("Library/Logs", isDirectory: true)
        let cargoCache = home.appendingPathComponent(".cargo/registry/cache", isDirectory: true)
        let derivedData = home.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)
        let simulators = home.appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
        let trash = home.appendingPathComponent(".Trash", isDirectory: true)
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }

        return [
            CleanupTarget(
                id: "caches",
                title: localized("App & System Caches"),
                description: localized("Everything in ~/Library/Caches — every app rebuilds this from scratch."),
                kind: .wholeFolderContents,
                safety: .safe,
                isAvailable: { true },
                isBlocked: { nil },
                resolve: { [home.appendingPathComponent("Library/Caches", isDirectory: true)] }
            ),
            CleanupTarget(
                id: "npm",
                title: localized("npm Package Cache"),
                description: localized("~/.npm — npm re-downloads packages as needed."),
                kind: .wholeFolderContents,
                safety: .safe,
                isAvailable: { FileManager.default.fileExists(atPath: npmDir.path) },
                isBlocked: { nil },
                resolve: { [npmDir] }
            ),
            CleanupTarget(
                id: "dotCache",
                title: localized("CLI Tool Cache"),
                description: localized("~/.cache — shared cache folder used by many command-line dev tools."),
                kind: .wholeFolderContents,
                safety: .safe,
                isAvailable: { FileManager.default.fileExists(atPath: cacheDir.path) },
                isBlocked: { nil },
                resolve: { [cacheDir] }
            ),
            CleanupTarget(
                id: "logs",
                title: localized("Logs"),
                description: localized("~/Library/Logs — app and crash logs, safe to clear."),
                kind: .wholeFolderContents,
                safety: .safe,
                isAvailable: { exists(logs) },
                isBlocked: { nil },
                resolve: { [logs] }
            ),
            CleanupTarget(
                id: "cargo",
                title: localized("Cargo Download Cache"),
                description: localized("~/.cargo/registry/cache — Cargo re-downloads crates as needed."),
                kind: .wholeFolderContents,
                safety: .safe,
                isAvailable: { exists(cargoCache) },
                isBlocked: { nil },
                resolve: { [cargoCache] }
            ),
            CleanupTarget(
                id: "derivedData",
                title: localized("Xcode Build Files"),
                description: localized("DerivedData — Xcode rebuilds it on the next build."),
                kind: .wholeFolderContents,
                safety: .safe,
                isAvailable: { exists(derivedData) },
                isBlocked: { nil },
                resolve: { [derivedData] }
            ),
            CleanupTarget(
                id: "simulators",
                title: localized("Unavailable Simulators"),
                description: localized("Runs “xcrun simctl delete unavailable” for simulators of removed Xcode versions."),
                kind: .shellCommand(executable: "/usr/bin/xcrun", arguments: ["simctl", "delete", "unavailable"]),
                safety: .safe,
                isAvailable: { exists(simulators) },
                isBlocked: { nil },
                resolve: { [] }
            ),
            CleanupTarget(
                id: "pnpmStore",
                title: localized("pnpm Store"),
                description: localized("Runs “pnpm store prune” to drop packages nothing references anymore."),
                kind: .shellCommand(executable: which("pnpm") ?? "", arguments: ["store", "prune"]),
                safety: .safe,
                isAvailable: { which("pnpm") != nil },
                isBlocked: { nil },
                resolve: { [] }
            ),
            CleanupTarget(
                id: "dockerPrune",
                title: localized("Docker Unused Data"),
                description: localized("Removes ALL unused images, containers, and volumes not currently in use — off by default, more destructive than the rest."),
                kind: .shellCommand(executable: dockerPath ?? "", arguments: ["system", "prune", "-a", "--volumes", "-f"]),
                safety: .review,
                isAvailable: {
                    guard FileManager.default.fileExists(atPath: dockerSocket.path), let dockerPath else { return false }
                    return run(dockerPath, ["system", "df"])
                },
                isBlocked: { nil },
                resolve: { [] }
            ),
            CleanupTarget(
                id: "appSupportCaches",
                title: localized("App Cache Subfolders"),
                description: localized("Cache-style folders (Cache, GPUCache, Code Cache…) found anywhere under Application Support. Never touches saved app data."),
                kind: .exactDirectories,
                safety: .safe,
                isAvailable: { true },
                isBlocked: { nil },
                resolve: { findAllowlistedCacheDirs() }
            ),
            CleanupTarget(
                id: "cursorBackup",
                title: localized("Cursor Database Backup"),
                description: localized("state.vscdb.backup — a leftover backup file, always safe to remove."),
                kind: .exactFile,
                safety: .safe,
                isAvailable: { FileManager.default.fileExists(atPath: cursorBackup.path) },
                isBlocked: { nil },
                resolve: { [cursorBackup] }
            ),
            CleanupTarget(
                id: "cursorVacuum",
                title: localized("Compact Cursor Database"),
                description: localized("VACUUMs state.vscdb, reclaiming space from a known chat-history bloat bug. No data is lost."),
                kind: .sqliteVacuum,
                safety: .safe,
                isAvailable: { FileManager.default.fileExists(atPath: cursorDB.path) },
                isBlocked: { cursorRunning ? localized("Quit Cursor first to compact its database") : nil },
                resolve: { [cursorDB] }
            ),
            CleanupTarget(
                id: "oldNodeModules",
                title: localized("Old node_modules"),
                description: "",
                kind: .trashDirectories,
                safety: .review,
                isAvailable: { true },
                isBlocked: { nil },
                resolve: { projectScan().nodeModules },
                describe: { describeOldProjects($0) }
            ),
            CleanupTarget(
                id: "buildOutput",
                title: localized("Old build output"),
                description: "",
                kind: .trashDirectories,
                safety: .review,
                isAvailable: { true },
                isBlocked: { nil },
                resolve: { projectScan().buildOutput },
                describe: { describeBuildOutput($0) }
            ),
            CleanupTarget(
                id: "releaseBuilds",
                title: localized("Old release builds"),
                description: "",
                kind: .trashDirectories,
                safety: .review,
                isAvailable: { true },
                isBlocked: { nil },
                resolve: { projectScan().releaseBuilds },
                describe: { describeReleaseBuilds($0) }
            ),
            CleanupTarget(
                id: "trash",
                title: localized("Trash"),
                description: localized("Empties the Trash for good — what is there can no longer be put back."),
                kind: .wholeFolderContents,
                safety: .review,
                isAvailable: { true },
                isBlocked: { trashReadable ? nil : localized("Needs Full Disk Access") },
                resolve: { [trash] }
            ),
        ]
    }
}

private extension FileManager {
    /// Recursive allocated size of everything under `url`. Used instead of
    /// shelling out to `du -sh`, which this only falls back to if a target
    /// ever needs sizing this can't reach.
    func allocatedSize(of url: URL) -> Int64 {
        if let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]),
           values.isDirectory == false {
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .isDirectoryKey, .linkCountKey]
        guard let enumerator = enumerator(at: url, includingPropertiesForKeys: keys, options: []) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isDirectory != true
            else { continue }
            // A hard-linked file (pnpm links every package into each project
            // from one store) counts its share, not its whole size per link —
            // otherwise ten projects sharing one copy read as ten copies.
            let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
            total += size / Int64(max(1, values.linkCount ?? 1))
        }
        return total
    }
}
