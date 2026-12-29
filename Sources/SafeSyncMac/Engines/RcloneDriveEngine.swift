import Foundation

public final class RcloneDriveEngine: SyncEngineProtocol {
    public let engineType: SyncEngineType = .rcloneGDrive
    private let binaryLocator: BinaryLocator

    /// Mandatory low-RAM / low-CPU flags for every rclone invocation.
    public static let mandatoryLowRamFlags: [String] = [
        "--use-mmap",
        "--buffer-size", "4M",
        "--checkers", "2",
        "--tpslimit", "4",
        "--fast-list",
        "--low-level-retries", "2",
        "--retries", "1"
    ]

    public init(binaryLocator: BinaryLocator) {
        self.binaryLocator = binaryLocator
    }

    private func rcloneBinary() throws -> String {
        guard let path = binaryLocator.locateRclone() else {
            throw SyncEngineError.binaryNotFound("rclone")
        }
        return path
    }

    public static func remoteTarget(profile: SyncProfile, relPath: String = "") -> String {
        let base = profile.remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let rel = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let combined: String
        if base.isEmpty {
            combined = rel
        } else if rel.isEmpty {
            combined = base
        } else {
            combined = "\(base)/\(rel)"
        }
        if profile.remoteName == "local" || profile.remoteName.isEmpty {
            return combined.hasPrefix("/") ? combined : "/\(combined)"
        }
        return "\(profile.remoteName):\(combined)"
    }

    /// Validates exclude file fail-closed: MUST exist, be readable, and be non-empty.
    public static func validateExcludeFile(at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path),
              FileManager.default.isReadableFile(atPath: url.path) else {
            throw SyncEngineError.excludeFileInvalid("Exclude file missing or unreadable: \(url.path)")
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty,
              let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SyncEngineError.excludeFileInvalid("Exclude file is empty: \(url.path)")
        }
    }

    /// Builds rclone directory sync/copy arguments.
    /// INVARIANTS:
    /// - Always includes mandatory low-RAM flags.
    /// - Always validates non-empty `--exclude-from`.
    /// - NEVER includes `--delete-excluded`.
    /// - Includes `--max-delete` when syncing.
    public static func buildSyncArguments(
        profile: SyncProfile,
        excludeFileURL: URL,
        backupDir: String?,
        dryRun: Bool,
        isHeavy: Bool = false
    ) throws -> [String] {
        try validateExcludeFile(at: excludeFileURL)

        let subcommand = (profile.mode == .localToRemoteCopy || profile.mode == .offloadArchive) ? "copy" : "sync"
        var args: [String] = [
            subcommand,
            profile.localPath,
            remoteTarget(profile: profile)
        ]
        args.append(contentsOf: mandatoryLowRamFlags)

        if isHeavy {
            args.append(contentsOf: ["--transfers", "1", "--drive-chunk-size", "16M"])
        } else {
            args.append(contentsOf: ["--transfers", "2"])
        }

        args.append(contentsOf: ["--exclude-from", excludeFileURL.path])

        if subcommand == "sync" {
            args.append(contentsOf: ["--max-delete", "\(profile.maxDelete)"])
        }

        if let backupDir = backupDir, !backupDir.isEmpty {
            let fullBackup = (profile.remoteName == "local" || profile.remoteName.isEmpty)
                ? backupDir
                : "\(profile.remoteName):\(backupDir)"
            args.append(contentsOf: ["--backup-dir", fullBackup])
        }

        if dryRun {
            args.append("--dry-run")
        }

        return args
    }

    public static func buildFileUploadArguments(
        profile: SyncProfile,
        localFile: URL,
        relPath: String,
        backupDir: String?,
        dryRun: Bool,
        isHeavy: Bool
    ) -> [String] {
        var args: [String] = [
            "copyto",
            localFile.path,
            remoteTarget(profile: profile, relPath: relPath)
        ]
        args.append(contentsOf: mandatoryLowRamFlags)
        if isHeavy {
            args.append(contentsOf: ["--transfers", "1", "--drive-chunk-size", "16M"])
        } else {
            args.append(contentsOf: ["--transfers", "2"])
        }
        if let backupDir = backupDir, !backupDir.isEmpty {
            let fullBackup = (profile.remoteName == "local" || profile.remoteName.isEmpty)
                ? backupDir
                : "\(profile.remoteName):\(backupDir)"
            args.append(contentsOf: ["--backup-dir", fullBackup])
        }
        if dryRun {
            args.append("--dry-run")
        }
        return args
    }

    private func checkForAuthExpiry(stderr: String, profile: SyncProfile) throws {
        let lower = stderr.lowercased()
        if lower.contains("invalid_grant") ||
            lower.contains("token has been expired") ||
            lower.contains("oauth2: cannot fetch token") ||
            lower.contains("401 unauthorized") {
            throw SyncEngineError.authExpired(account: profile.accountEmail, detail: stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private struct LsJsonItem: Decodable {
        let Path: String?
        let Name: String?
        let Size: Int64?
        let ModTime: String?
        let IsDir: Bool?
        let ID: String?
        let Hashes: [String: String]?
    }

    public func statRemote(profile: SyncProfile, relPath: String) async throws -> RemoteItemMeta? {
        let bin = try rcloneBinary()
        let target = RcloneDriveEngine.remoteTarget(profile: profile, relPath: relPath)
        let args = ["lsjson", "--hash", "--stat", target] + RcloneDriveEngine.mandatoryLowRamFlags
        let res = try await SubprocessRunner.run(
            executablePath: bin,
            arguments: args,
            environment: KeychainHelper.rcloneEnvironment(),
            qos: .utility
        )
        if res.exitCode != 0 {
            try checkForAuthExpiry(stderr: res.stderr, profile: profile)
            if res.stderr.lowercased().contains("not found") || res.exitCode == 3 {
                return nil
            }
            throw SyncEngineError.processFailed(command: "rclone lsjson --stat", exitCode: res.exitCode, stderr: res.stderr)
        }
        guard let data = res.stdout.data(using: .utf8),
              let item = try? JSONDecoder().decode(LsJsonItem.self, from: data) else {
            return nil
        }
        let mtime = parseISO8601(item.ModTime)
        return RemoteItemMeta(
            remotePath: relPath,
            remoteID: item.ID,
            sizeBytes: item.Size ?? 0,
            md5: item.Hashes?["md5"] ?? item.Hashes?["MD5"],
            mtime: mtime,
            isDir: item.IsDir ?? false
        )
    }

    public func listRemote(profile: SyncProfile) async throws -> [RemoteItemMeta] {
        let bin = try rcloneBinary()
        let target = RcloneDriveEngine.remoteTarget(profile: profile)
        let args = ["lsjson", "--hash", "-R", target] + RcloneDriveEngine.mandatoryLowRamFlags
        let res = try await SubprocessRunner.run(
            executablePath: bin,
            arguments: args,
            environment: KeychainHelper.rcloneEnvironment(),
            qos: .utility
        )
        if res.exitCode != 0 {
            try checkForAuthExpiry(stderr: res.stderr, profile: profile)
            throw SyncEngineError.processFailed(command: "rclone lsjson", exitCode: res.exitCode, stderr: res.stderr)
        }
        guard let data = res.stdout.data(using: .utf8),
              let items = try? JSONDecoder().decode([LsJsonItem].self, from: data) else {
            return []
        }
        return items.map { item in
            RemoteItemMeta(
                remotePath: item.Path ?? item.Name ?? "",
                remoteID: item.ID,
                sizeBytes: item.Size ?? 0,
                md5: item.Hashes?["md5"] ?? item.Hashes?["MD5"],
                mtime: parseISO8601(item.ModTime),
                isDir: item.IsDir ?? false
            )
        }
    }

    public func uploadFile(
        profile: SyncProfile,
        localFile: URL,
        relPath: String,
        backupDir: String?,
        dryRun: Bool,
        isHeavy: Bool
    ) async throws -> RemoteItemMeta {
        let bin = try rcloneBinary()
        let args = RcloneDriveEngine.buildFileUploadArguments(
            profile: profile,
            localFile: localFile,
            relPath: relPath,
            backupDir: backupDir,
            dryRun: dryRun,
            isHeavy: isHeavy
        )
        let res = try await SubprocessRunner.run(
            executablePath: bin,
            arguments: args,
            environment: KeychainHelper.rcloneEnvironment(),
            qos: isHeavy ? .background : .utility
        )
        if res.exitCode != 0 {
            try checkForAuthExpiry(stderr: res.stderr, profile: profile)
            throw SyncEngineError.processFailed(command: "rclone copyto", exitCode: res.exitCode, stderr: res.stderr)
        }
        if dryRun {
            let (size, mtime) = try FileSafety.fileSizeAndMtime(of: localFile)
            return RemoteItemMeta(remotePath: relPath, remoteID: nil, sizeBytes: size, md5: nil, mtime: mtime)
        }
        if let meta = try await statRemote(profile: profile, relPath: relPath) {
            return meta
        }
        let (size, mtime) = try FileSafety.fileSizeAndMtime(of: localFile)
        return RemoteItemMeta(remotePath: relPath, remoteID: nil, sizeBytes: size, md5: nil, mtime: mtime)
    }

    public func downloadFile(
        profile: SyncProfile,
        relPath: String,
        toLocalFile: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let bin = try rcloneBinary()
        let target = RcloneDriveEngine.remoteTarget(profile: profile, relPath: relPath)
        let args = ["copyto", target, toLocalFile.path] + RcloneDriveEngine.mandatoryLowRamFlags + ["--transfers", "1"]
        progress?(0.1)
        let res = try await SubprocessRunner.run(
            executablePath: bin,
            arguments: args,
            environment: KeychainHelper.rcloneEnvironment(),
            qos: .utility
        )
        if res.exitCode != 0 {
            try checkForAuthExpiry(stderr: res.stderr, profile: profile)
            throw SyncEngineError.processFailed(command: "rclone copyto (download)", exitCode: res.exitCode, stderr: res.stderr)
        }
        progress?(1.0)
    }

    public func deleteRemote(profile: SyncProfile, relPath: String, dryRun: Bool) async throws {
        if dryRun { return }
        let bin = try rcloneBinary()
        let target = RcloneDriveEngine.remoteTarget(profile: profile, relPath: relPath)
        let args = ["deletefile", target] + RcloneDriveEngine.mandatoryLowRamFlags
        let res = try await SubprocessRunner.run(
            executablePath: bin,
            arguments: args,
            environment: KeychainHelper.rcloneEnvironment(),
            qos: .utility
        )
        if res.exitCode != 0 {
            try checkForAuthExpiry(stderr: res.stderr, profile: profile)
            throw SyncEngineError.processFailed(command: "rclone deletefile", exitCode: res.exitCode, stderr: res.stderr)
        }
    }

    public func createShareLink(profile: SyncProfile, relPath: String, remoteID: String?) async throws -> URL {
        let bin = try rcloneBinary()
        let target = RcloneDriveEngine.remoteTarget(profile: profile, relPath: relPath)
        let args = ["link", target] + RcloneDriveEngine.mandatoryLowRamFlags
        let res = try await SubprocessRunner.run(
            executablePath: bin,
            arguments: args,
            environment: KeychainHelper.rcloneEnvironment(),
            qos: .utility
        )
        if res.exitCode != 0 {
            try checkForAuthExpiry(stderr: res.stderr, profile: profile)
            throw SyncEngineError.processFailed(command: "rclone link", exitCode: res.exitCode, stderr: res.stderr)
        }
        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else {
            throw SyncEngineError.processFailed(command: "rclone link", exitCode: 0, stderr: "Invalid URL: \(trimmed)")
        }
        return url
    }

    public func webURL(profile: SyncProfile, relPath: String, remoteID: String?) -> URL? {
        var components: URLComponents
        if let id = remoteID, !id.isEmpty {
            components = URLComponents(string: "https://drive.google.com/file/d/\(id)/view")!
        } else {
            let name = (relPath as NSString).lastPathComponent
            components = URLComponents(string: "https://drive.google.com/drive/search")!
            components.queryItems = [URLQueryItem(name: "q", value: name)]
        }
        var items = components.queryItems ?? []
        if !profile.accountEmail.isEmpty {
            items.append(URLQueryItem(name: "authuser", value: profile.accountEmail))
        }
        components.queryItems = items
        return components.url
    }

    private func parseISO8601(_ str: String?) -> TimeInterval {
        guard let str = str else { return Date().timeIntervalSince1970 }
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fmt.date(from: str) { return d.timeIntervalSince1970 }
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.date(from: str)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
    }
}
