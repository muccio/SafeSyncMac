import Foundation
import AppKit
import SQLite3

public struct RunningAppInfo: Equatable, Sendable {
    public let bundleIdentifier: String?
    public let localizedName: String?

    public init(bundleIdentifier: String?, localizedName: String?) {
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
    }
}

public protocol RunningAppProvider: Sendable {
    func runningApplications() -> [RunningAppInfo]
}

public struct SystemRunningAppProvider: RunningAppProvider {
    public init() {}

    public func runningApplications() -> [RunningAppInfo] {
        NSWorkspace.shared.runningApplications.map {
            RunningAppInfo(bundleIdentifier: $0.bundleIdentifier, localizedName: $0.localizedName)
        }
    }
}

public struct DiscoveredHostSync: Equatable, Identifiable, Sendable {
    public let id: String
    public let sourceApp: String
    public let engine: SyncEngineType
    public let accountEmail: String
    public let localPath: String
    public let remotePath: String

    public init(
        id: String = UUID().uuidString,
        sourceApp: String,
        engine: SyncEngineType,
        accountEmail: String,
        localPath: String,
        remotePath: String
    ) {
        self.id = id
        self.sourceApp = sourceApp
        self.engine = engine
        self.accountEmail = accountEmail
        self.localPath = localPath
        self.remotePath = remotePath
    }

    /// Converts discovered sync into a SafeSyncMac profile.
    /// INVARIANT: Always defaults to `enabled: false, dry_run: true`.
    public func toSafeProfile(remoteName: String? = nil) -> SyncProfile {
        let derivedRemote = remoteName ?? (engine == .mega ? "mega" : "gdrive_\(accountEmail.replacingOccurrences(of: "@", with: "_").replacingOccurrences(of: ".", with: "_"))")
        return SyncProfile(
            name: "\(sourceApp) - \((localPath as NSString).lastPathComponent)",
            engine: engine,
            accountEmail: accountEmail,
            remoteName: derivedRemote,
            localPath: localPath,
            remotePath: remotePath,
            mode: engine == .mega ? .bidirectionalActive : .localToRemoteDev,
            enabled: false,
            dryRun: true
        )
    }
}

public enum CollisionError: Error, LocalizedError, Equatable {
    case hostAppRunningOverlap(appName: String, localPath: String)

    public var errorDescription: String? {
        switch self {
        case .hostAppRunningOverlap(let appName, let path):
            return "Impossibile abilitare il profilo: '\(appName)' è attualmente in esecuzione e potrebbe sincronizzare '\(path)'. Metti in pausa o chiudi '\(appName)' prima di abilitare."
        }
    }
}

public final class HostAppImporter {
    private let runningAppProvider: RunningAppProvider
    private let homeDirectory: URL

    public init(
        runningAppProvider: RunningAppProvider = SystemRunningAppProvider(),
        homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    ) {
        self.runningAppProvider = runningAppProvider
        self.homeDirectory = homeDirectory
    }

    /// Checks if MEGAsync or Google Drive Desktop is currently running and would collide with `profile`.
    public func checkHostCollision(
        for profile: SyncProfile,
        discoveredHostPaths: [DiscoveredHostSync]? = nil
    ) throws {
        let running = runningAppProvider.runningApplications()
        let megaRunning = running.contains { app in
            let bid = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            // Ignore Finder/Shell/QuickLook extensions (.appex) that macOS keeps alive even after MEGAsync is quit
            if bid.contains("finder") || bid.contains("shellext") || bid.contains("extension") || bid.contains("quicklook") {
                return false
            }
            return bid == "mega.mac" || bid == "nz.mega.megasync" || name == "megasync"
        }
        let gdriveRunning = running.contains { app in
            let bid = (app.bundleIdentifier ?? "").lowercased()
            let name = (app.localizedName ?? "").lowercased()
            if bid.contains("finder") || bid.contains("fpext") || bid.contains("extension") || bid.contains("quicklook") {
                return false
            }
            return bid == "com.google.drivefs" || name == "google drive" || name == "google drivefs"
        }

        let targetPath = ConfigStore.standardizePath(profile.localPath)
        guard !targetPath.isEmpty else { return }

        let knownSyncs = discoveredHostPaths ?? discoverAllReadOnly()
        let overlappingMega = knownSyncs.contains { sync in
            sync.engine == .mega && pathsOverlap(targetPath, ConfigStore.standardizePath(sync.localPath))
        }
        let overlappingGDrive = knownSyncs.contains { sync in
            sync.engine == .rcloneGDrive && pathsOverlap(targetPath, ConfigStore.standardizePath(sync.localPath))
        }

        if megaRunning && (profile.engine == .mega || overlappingMega) {
            throw CollisionError.hostAppRunningOverlap(appName: "MEGAsync", localPath: targetPath)
        }
        if gdriveRunning && (profile.engine == .rcloneGDrive || overlappingGDrive) {
            throw CollisionError.hostAppRunningOverlap(appName: "Google Drive", localPath: targetPath)
        }
    }

    private func pathsOverlap(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    /// Strictly READ-ONLY discovery of MEGAsync and Google DriveFS folders.
    /// Never modifies host app files and never reads/decrypts auth tokens.
    public func discoverAllReadOnly() -> [DiscoveredHostSync] {
        var results: [DiscoveredHostSync] = []
        results.append(contentsOf: discoverMegaSyncReadOnly())
        results.append(contentsOf: discoverDriveFSReadOnly())
        return results
    }

    public func discoverMegaSyncReadOnly() -> [DiscoveredHostSync] {
        let megaDir = homeDirectory.appendingPathComponent("Library/Application Support/Mega Limited/MEGAsync")
        let cfgURL = megaDir.appendingPathComponent("MEGAsync.cfg")
        guard FileManager.default.isReadableFile(atPath: cfgURL.path),
              let content = try? String(contentsOf: cfgURL, encoding: .utf8) else {
            return []
        }

        var localPaths: [String] = []
        for line in content.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().contains("localpath") || trimmed.lowercased().contains("syncs\\") {
                if let eqIdx = trimmed.firstIndex(of: "=") {
                    let val = String(trimmed[trimmed.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if val.hasPrefix("/") {
                        localPaths.append(val)
                    }
                }
            }
        }

        return Array(Set(localPaths)).sorted().map { path in
            DiscoveredHostSync(
                sourceApp: "MEGAsync",
                engine: .mega,
                accountEmail: "mega-account",
                localPath: path,
                remotePath: "/" + (path as NSString).lastPathComponent
            )
        }
    }

    public func discoverDriveFSReadOnly() -> [DiscoveredHostSync] {
        let driveFSDir = homeDirectory.appendingPathComponent("Library/Application Support/Google/DriveFS")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: driveFSDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [DiscoveredHostSync] = []
        for entry in entries {
            let mirrorDB = entry.appendingPathComponent("mirror_sqlite.db")
            guard FileManager.default.isReadableFile(atPath: mirrorDB.path) else { continue }
            let paths = readMirrorRootsFromSQLiteReadOnly(dbURL: mirrorDB)
            for p in paths {
                results.append(DiscoveredHostSync(
                    sourceApp: "Google Drive",
                    engine: .rcloneGDrive,
                    accountEmail: entry.lastPathComponent,
                    localPath: p,
                    remotePath: "/"
                ))
            }
        }
        return results
    }

    /// Opens a SQLite DB strictly READ-ONLY using a temporary snapshot copy in /tmp + `mode=ro&immutable=1`.
    private func readMirrorRootsFromSQLiteReadOnly(dbURL: URL) -> [String] {
        let tmpCopy = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("safesync_ro_\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmpCopy) }

        do {
            try FileManager.default.copyItem(at: dbURL, to: tmpCopy)
        } catch {
            return []
        }

        let uri = "file:\(tmpCopy.path)?mode=ro&immutable=1"
        var db: OpaquePointer?
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            if let db = db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }

        var found: [String] = []
        let candidateQueries = [
            "SELECT local_path FROM mirror_roots;",
            "SELECT path FROM mirror_roots;"
        ]
        for query in candidateQueries {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let cstr = sqlite3_column_text(stmt, 0) {
                        let p = String(cString: cstr)
                        if p.hasPrefix("/") { found.append(p) }
                    }
                }
                sqlite3_finalize(stmt)
                if !found.isEmpty { break }
            }
        }
        return found
    }
}
