import Foundation

public final class MegaCmdEngine: SyncEngineProtocol {
    public let engineType: SyncEngineType = .mega
    private let binaryLocator: BinaryLocator

    public init(binaryLocator: BinaryLocator) {
        self.binaryLocator = binaryLocator
    }

    private func tool(_ name: String) throws -> String {
        guard let path = binaryLocator.locateMegaTool(name) else {
            throw SyncEngineError.binaryNotFound(name)
        }
        return path
    }

    public static func remoteFullPath(profile: SyncProfile, relPath: String) -> String {
        let base = profile.remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let rel = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if base.isEmpty {
            return "/" + rel
        }
        if rel.isEmpty {
            return "/" + base
        }
        return "/\(base)/\(rel)"
    }

    public func statRemote(profile: SyncProfile, relPath: String) async throws -> RemoteItemMeta? {
        let megaLs = try tool("mega-ls")
        let full = MegaCmdEngine.remoteFullPath(profile: profile, relPath: relPath)
        let res = try await SubprocessRunner.run(
            executablePath: megaLs,
            arguments: ["-l", "--show-handles", full],
            qos: .utility
        )
        if res.exitCode != 0 {
            if res.stderr.lowercased().contains("couldn't find") || res.stderr.lowercased().contains("not found") {
                return nil
            }
            throw SyncEngineError.processFailed(command: "mega-ls", exitCode: res.exitCode, stderr: res.stderr)
        }
        return parseMegaLsLine(res.stdout, remotePath: full)
    }

    public func listRemote(profile: SyncProfile) async throws -> [RemoteItemMeta] {
        let megaLs = try tool("mega-ls")
        let base = MegaCmdEngine.remoteFullPath(profile: profile, relPath: "")
        let res = try await SubprocessRunner.run(
            executablePath: megaLs,
            arguments: ["-l", "--show-handles", base],
            qos: .utility
        )
        guard res.exitCode == 0 else {
            throw SyncEngineError.processFailed(command: "mega-ls", exitCode: res.exitCode, stderr: res.stderr)
        }
        var items: [RemoteItemMeta] = []
        for line in res.stdout.components(separatedBy: .newlines) {
            if let meta = parseMegaLsLine(line, remotePath: base) {
                items.append(meta)
            }
        }
        return items
    }

    public func uploadFile(
        profile: SyncProfile,
        localFile: URL,
        relPath: String,
        backupDir: String?,
        dryRun: Bool,
        isHeavy: Bool
    ) async throws -> RemoteItemMeta {
        let (size, mtime) = try FileSafety.fileSizeAndMtime(of: localFile)
        let full = MegaCmdEngine.remoteFullPath(profile: profile, relPath: relPath)
        if dryRun {
            return RemoteItemMeta(remotePath: full, remoteID: nil, sizeBytes: size, md5: nil, mtime: mtime)
        }

        if let backupDir = backupDir, try await statRemote(profile: profile, relPath: relPath) != nil {
            let megaMv = try tool("mega-mv")
            let megaMkdir = try tool("mega-mkdir")
            let backupFull = "/\(backupDir.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/\(relPath)"
            let backupParent = (backupFull as NSString).deletingLastPathComponent
            _ = try? await SubprocessRunner.run(executablePath: megaMkdir, arguments: ["-p", backupParent])
            _ = try? await SubprocessRunner.run(executablePath: megaMv, arguments: [full, backupFull])
        }

        let megaPut = try tool("mega-put")
        let res = try await SubprocessRunner.run(
            executablePath: megaPut,
            arguments: ["-c", localFile.path, full],
            qos: isHeavy ? .background : .utility
        )
        guard res.exitCode == 0 else {
            throw SyncEngineError.processFailed(command: "mega-put", exitCode: res.exitCode, stderr: res.stderr)
        }
        if let meta = try await statRemote(profile: profile, relPath: relPath) {
            return meta
        }
        return RemoteItemMeta(remotePath: full, remoteID: nil, sizeBytes: size, md5: nil, mtime: mtime)
    }

    public func downloadFile(
        profile: SyncProfile,
        relPath: String,
        toLocalFile: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        let megaGet = try tool("mega-get")
        let full = MegaCmdEngine.remoteFullPath(profile: profile, relPath: relPath)
        progress?(0.1)
        let res = try await SubprocessRunner.run(
            executablePath: megaGet,
            arguments: [full, toLocalFile.path],
            qos: .utility
        )
        guard res.exitCode == 0 else {
            throw SyncEngineError.processFailed(command: "mega-get", exitCode: res.exitCode, stderr: res.stderr)
        }
        progress?(1.0)
    }

    public func deleteRemote(profile: SyncProfile, relPath: String, dryRun: Bool) async throws {
        if dryRun { return }
        let megaRm = try tool("mega-rm")
        let full = MegaCmdEngine.remoteFullPath(profile: profile, relPath: relPath)
        let res = try await SubprocessRunner.run(
            executablePath: megaRm,
            arguments: ["-f", full],
            qos: .utility
        )
        guard res.exitCode == 0 else {
            throw SyncEngineError.processFailed(command: "mega-rm", exitCode: res.exitCode, stderr: res.stderr)
        }
    }

    /// Configures native `mega-sync` for `bidirectional_active` profiles.
    public func ensureBidirectionalSync(profile: SyncProfile) async throws {
        guard profile.mode == .bidirectionalActive else { return }
        let megaSync = try tool("mega-sync")
        let remoteBase = MegaCmdEngine.remoteFullPath(profile: profile, relPath: "")
        let res = try await SubprocessRunner.run(
            executablePath: megaSync,
            arguments: [profile.localPath, remoteBase],
            qos: .utility
        )
        guard res.exitCode == 0 else {
            throw SyncEngineError.processFailed(command: "mega-sync", exitCode: res.exitCode, stderr: res.stderr)
        }
    }

    /// On-demand query of active MEGA transfers (NEVER called on an idle timer).
    public func queryActiveTransfers() async throws -> String {
        let megaTransfers = try tool("mega-transfers")
        let res = try await SubprocessRunner.run(executablePath: megaTransfers, arguments: [], qos: .utility)
        return res.stdout
    }

    public func createShareLink(profile: SyncProfile, relPath: String, remoteID: String?) async throws -> URL {
        let megaExport = try tool("mega-export")
        let full = MegaCmdEngine.remoteFullPath(profile: profile, relPath: relPath)
        let res = try await SubprocessRunner.run(
            executablePath: megaExport,
            arguments: ["-a", full],
            qos: .utility
        )
        guard res.exitCode == 0 else {
            throw SyncEngineError.processFailed(command: "mega-export", exitCode: res.exitCode, stderr: res.stderr)
        }
        if let range = res.stdout.range(of: #"https://mega\.nz/\S+"#, options: .regularExpression),
           let url = URL(string: String(res.stdout[range])) {
            return url
        }
        throw SyncEngineError.processFailed(command: "mega-export", exitCode: res.exitCode, stderr: "No mega.nz URL in output")
    }

    public func webURL(profile: SyncProfile, relPath: String, remoteID: String?) -> URL? {
        if let handle = remoteID, !handle.isEmpty {
            return URL(string: "https://mega.nz/fm/\(handle)")
        }
        return URL(string: "https://mega.nz/fm")
    }

    private func parseMegaLsLine(_ output: String, remotePath: String) -> RemoteItemMeta? {
        // Typical mega-ls -l --show-handles line:
        // ----    -        12345 29Dec2026 10:00:00 H:AbCdEf12 filename.ext
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("FLAGS") else { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 6 else { continue }
            let isDir = parts[0].hasPrefix("d")
            let size = Int64(parts[2]) ?? 0
            let handleToken = parts.first(where: { $0.hasPrefix("H:") }).map { String($0.dropFirst(2)) }
            return RemoteItemMeta(
                remotePath: remotePath,
                remoteID: handleToken,
                sizeBytes: size,
                md5: nil,
                mtime: Date().timeIntervalSince1970,
                isDir: isDir
            )
        }
        return nil
    }
}
