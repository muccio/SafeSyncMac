import Foundation
import CoreServices

public struct SyncProgressInfo: Equatable, Sendable {
    public let profileId: String
    public let completed: Int
    public let total: Int
    public let currentFile: String

    public var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(completed) / Double(total)))
    }
}

public struct StartupRecoveryReport: Equatable, Sendable {
    public var purgedTempFiles: Int = 0
    public var quarantinedDuplicateStubs: [String] = []
    public var preservedLocalFiles: [String] = []
}

public final class SyncOrchestrator {
    public let configStore: ConfigStore
    public let stateDB: StateDB
    public let stubManager: CloudStubManager
    public let hostImporter: HostAppImporter
    public let machineId: String

    public var debounceInterval: TimeInterval = 4.0
    public var onNotification: ((String, String) -> Void)?
    public var onStatusChange: ((String, ProfileStatus) -> Void)?
    public var onQueueChange: (() -> Void)?
    public var onSyncProgress: ((String, SyncProgressInfo?) -> Void)?

    private let engineFactory: (SyncProfile) -> SyncEngineProtocol
    private let stateLock = NSLock()
    private var profileStatuses: [String: ProfileStatus] = [:]
    private var activeStreams: [String: FSEventStreamRef] = [:]
    private var debounceTimers: [String: DispatchWorkItem] = [:]
    private var pendingChangedPaths: [String: Set<String>] = [:]
    private let fsEventQueue = DispatchQueue(label: "com.safesyncmac.fsevents", qos: .utility)

    public static let hardIgnoredNames: Set<String> = [
        ".safesync_sentinel",
        ".cloudsync_tmp",
        ".safesync_quarantine_stubs",
        "venv",
        ".venv",
        "__pycache__",
        "node_modules",
        ".DS_Store"
    ]

    public init(
        configStore: ConfigStore,
        stateDB: StateDB,
        stubManager: CloudStubManager = CloudStubManager(),
        hostImporter: HostAppImporter = HostAppImporter(),
        machineId: String? = nil,
        engineFactory: ((SyncProfile) -> SyncEngineProtocol)? = nil
    ) {
        self.configStore = configStore
        self.stateDB = stateDB
        self.stubManager = stubManager
        self.hostImporter = hostImporter
        self.machineId = machineId ?? configStore.getSettings().machineId

        if let factory = engineFactory {
            self.engineFactory = factory
        } else {
            self.engineFactory = { profile in
                let settings = configStore.getSettings()
                let locator = BinaryLocator(
                    rcloneOverride: settings.rclonePathOverride,
                    megaBinDirOverride: settings.megaBinDirOverride
                )
                switch profile.engine {
                case .mega: return MegaCmdEngine(binaryLocator: locator)
                case .rcloneGDrive: return RcloneDriveEngine(binaryLocator: locator)
                }
            }
        }
    }

    deinit {
        stopAllWatchers()
    }

    public func engine(for profile: SyncProfile) -> SyncEngineProtocol {
        engineFactory(profile)
    }

    public func status(for profileId: String) -> ProfileStatus {
        stateLock.lock()
        defer { stateLock.unlock() }
        return profileStatuses[profileId] ?? .idle
    }

    private func setStatus(_ status: ProfileStatus, for profileId: String) {
        stateLock.lock()
        profileStatuses[profileId] = status
        stateLock.unlock()
        onStatusChange?(profileId, status)
    }

    // MARK: - Path Filtering (called directly inside FSEvents callback before allocating/touching SQLite)

    public static func shouldIgnorePath(_ relPath: String, extraExcludes: [String] = []) -> Bool {
        let normalized = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalized.isEmpty else { return true }

        let components = normalized.split(separator: "/").map(String.init)
        for comp in components {
            if hardIgnoredNames.contains(comp) { return true }
            if comp == "Icon\r" { return true }
            if comp.hasSuffix(".\(CloudStubManager.stubExtension)") { return true }
            if comp.hasPrefix("~$") { return true }
            if comp.hasSuffix(".tmp") { return true }
        }

        for rawPattern in extraExcludes {
            let pat = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pat.isEmpty else { continue }
            let cleaned = pat.hasSuffix("/**") ? String(pat.dropLast(3)) : pat
            if cleaned.hasPrefix("*.") {
                let ext = String(cleaned.dropFirst(1))
                if normalized.hasSuffix(ext) { return true }
            } else if cleaned.hasSuffix("*") {
                let prefix = String(cleaned.dropLast(1))
                if components.contains(where: { $0.hasPrefix(prefix) }) { return true }
            } else {
                if components.contains(cleaned) || normalized == cleaned || normalized.hasPrefix(cleaned + "/") {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Profile Activation & Collision Guard

    public func enableProfile(id: String) throws {
        guard var profile = configStore.profile(id: id) else { return }
        guard !profile.localPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigValidationError.emptyLocalPath
        }
        try hostImporter.checkHostCollision(for: profile)
        try FileSafety.writeSentinel(for: profile, machineId: machineId)
        profile.enabled = true
        try configStore.upsertProfile(profile)
        setStatus(.idle, for: profile.id)
        if profile.autoWatch {
            startWatcher(for: profile)
        }
        stateDB.appendAuditLog(profileId: profile.id, level: "INFO", action: "ENABLE", message: "Enabled profile \(profile.name)")
    }

    public func setAutoWatch(profileId: String, enabled: Bool) {
        guard var profile = configStore.profile(id: profileId) else { return }
        profile.autoWatch = enabled
        try? configStore.upsertProfile(profile)
        if enabled && profile.enabled {
            startWatcher(for: profile)
        } else {
            stopWatcher(for: profileId)
        }
    }

    public func pauseProfile(id: String, status: ProfileStatus = .paused, reason: String) {
        if var profile = configStore.profile(id: id) {
            profile.enabled = false
            try? configStore.upsertProfile(profile)
        }
        stopWatcher(for: id)
        setStatus(status, for: id)
        stateDB.appendAuditLog(profileId: id, level: "WARN", action: "PAUSE", message: reason)
        onNotification?("SafeSyncMac — Profilo in pausa", reason)
    }

    // MARK: - Fail-Closed Dynamic Exclude File

    public func generateExcludeFile(for profile: SyncProfile) throws -> URL {
        let excludesDir = configStore.baseDirectory.appendingPathComponent("excludes", isDirectory: true)
        try FileManager.default.createDirectory(at: excludesDir, withIntermediateDirectories: true)
        let excludeURL = excludesDir.appendingPathComponent("\(profile.id).exclude")

        var lines: [String] = [
            "*.cloudstub",
            FileSafety.sentinelFileName,
            "\(FileSafety.stagingDirName)/**",
            ".safesync_quarantine_stubs/**",
            "Icon\r"
        ]
        lines.append(contentsOf: profile.excludes)
        let dehydrated = stateDB.dehydratedPaths(for: profile.id)
        for rel in dehydrated {
            lines.append("/\(rel.trimmingCharacters(in: CharacterSet(charactersIn: "/")))")
        }

        // Deduplicate preserving order
        var seen = Set<String>()
        let uniqueLines = lines.filter { seen.insert($0).inserted }
        let content = uniqueLines.joined(separator: "\n") + "\n"
        try FileSafety.atomicWrite(Data(content.utf8), to: excludeURL, permissions: 0o600)
        try RcloneDriveEngine.validateExcludeFile(at: excludeURL)
        return excludeURL
    }

    // MARK: - Startup Crash Recovery

    @discardableResult
    public func runStartupRecovery(for profile: SyncProfile) -> StartupRecoveryReport {
        var report = StartupRecoveryReport()
        let rootURL = URL(fileURLWithPath: profile.localPath, isDirectory: true)
        let fm = FileManager.default

        // 1. Purge .cloudsync_tmp/ orphans
        let stagingDir = rootURL.appendingPathComponent(FileSafety.stagingDirName, isDirectory: true)
        if let tmpItems = try? fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil) {
            for item in tmpItems {
                try? fm.removeItem(at: item)
                report.purgedTempFiles += 1
            }
        }

        // 2. Detect duplicate (<file> + <file>.cloudstub): NEVER delete <file>, quarantine duplicate stub
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else {
            return report
        }

        let quarantineDir = rootURL.appendingPathComponent(".safesync_quarantine_stubs", isDirectory: true)
        for case let fileURL as URL in enumerator {
            if fileURL.path.contains("/.safesync_quarantine_stubs/") ||
               fileURL.path.contains("/\(FileSafety.stagingDirName)/") {
                continue
            }
            if fileURL.pathExtension == CloudStubManager.stubExtension {
                let original = CloudStubManager.originalURL(for: fileURL)
                if fm.fileExists(atPath: original.path) {
                    // NEVER auto-delete original; quarantine duplicate stub & flag conflict
                    try? fm.createDirectory(at: quarantineDir, withIntermediateDirectories: true)
                    let qDest = quarantineDir.appendingPathComponent("\(UUID().uuidString)_\(fileURL.lastPathComponent)")
                    chmod(fileURL.path, 0o644)
                    try? fm.moveItem(at: fileURL, to: qDest)

                    let relOriginal = relativePath(of: original, root: rootURL)
                    report.preservedLocalFiles.append(relOriginal)
                    report.quarantinedDuplicateStubs.append(fileURL.lastPathComponent)

                    let conflictStub = StubRecord(
                        profileId: profile.id,
                        relPath: relOriginal,
                        state: "CONFLICT",
                        remoteId: nil,
                        sizeBytes: (try? FileSafety.fileSizeAndMtime(of: original).size) ?? 0,
                        checksum: nil,
                        originalMtime: (try? FileSafety.fileSizeAndMtime(of: original).mtime) ?? 0,
                        dehydratedAt: Date().timeIntervalSince1970
                    )
                    try? stateDB.upsertStub(conflictStub)
                    stateDB.appendAuditLog(
                        profileId: profile.id,
                        level: "WARN",
                        action: "RECOVERY_CONFLICT",
                        message: "Preserved local file \(relOriginal) and quarantined duplicate stub \(fileURL.lastPathComponent)"
                    )
                }
            }
        }
        return report
    }

    // MARK: - Sync Cycle Execution (Fail-Closed)

    public func runSyncCycle(for profileId: String, onlyRelPaths: Set<String>? = nil) async throws -> SyncCycleReport {
        guard let profile = configStore.profile(id: profileId) else {
            return SyncCycleReport(abortedReason: "Profile not found")
        }

        // 1. Per-profile exclusive non-blocking flock()
        let lock = try ProfileLock.acquire(locksDirectory: configStore.locksDirectory, profileId: profile.id)
        defer { lock.release() }

        // 2. Sentinel Guard (HARD ABORT + pause profile on mismatch/missing/unwritable)
        do {
            try FileSafety.verifySentinel(for: profile)
        } catch {
            pauseProfile(id: profile.id, status: .paused, reason: "Sentinel check failed: \(error.localizedDescription)")
            return SyncCycleReport(dryRun: profile.dryRun, abortedReason: error.localizedDescription, needsReview: true)
        }

        // 3. Fail-Closed Dynamic Exclude File
        do {
            _ = try generateExcludeFile(for: profile)
        } catch {
            pauseProfile(id: profile.id, status: .error, reason: "Exclude file generation failed: \(error.localizedDescription)")
            return SyncCycleReport(dryRun: profile.dryRun, abortedReason: error.localizedDescription)
        }

        setStatus(.syncing, for: profile.id)
        var report = SyncCycleReport(dryRun: profile.dryRun)
        let eng = engine(for: profile)
        let rootURL = URL(fileURLWithPath: profile.localPath, isDirectory: true)
        let dehydratedSet = Set(stateDB.dehydratedPaths(for: profile.id))

        // 4. Enumerate local files (or inspect only changed paths for fast incremental watcher sync)
        var localFiles: [String: URL] = [:]
        if let subset = onlyRelPaths, !subset.isEmpty {
            for rel in subset {
                if SyncOrchestrator.shouldIgnorePath(rel, extraExcludes: profile.excludes) {
                    report.skippedIgnoredCount += 1
                    continue
                }
                let url = rootURL.appendingPathComponent(rel)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                    localFiles[rel] = url
                }
            }
        } else {
            let (scanned, skippedIgnored) = enumerateLocalFiles(rootURL: rootURL, excludes: profile.excludes)
            localFiles = scanned
            report.skippedIgnoredCount += skippedIgnored
        }

        // 5. Compute deletions & enforce --max-delete (NEVER delete dehydrated stubs' remote files!)
        let baselines = stateDB.allBaselines(for: profile.id)
        var pendingDeletes: [String] = []
        if profile.mode == .localToRemoteDev || profile.mode == .bidirectionalActive {
            for base in baselines {
                if let subset = onlyRelPaths, !subset.contains(base.relPath) {
                    continue
                }
                if localFiles[base.relPath] == nil && !dehydratedSet.contains(base.relPath) {
                    pendingDeletes.append(base.relPath)
                }
            }
        }

        if pendingDeletes.count > profile.maxDelete {
            let msg = "Max-delete limit exceeded (\(pendingDeletes.count) > \(profile.maxDelete)). Aborted with 0 remote deletions."
            pauseProfile(id: profile.id, status: .needsReview, reason: msg)
            report.abortedReason = msg
            report.needsReview = true
            return report
        }

        // 6. Upload new/modified files with fast-path baseline check + Heavy Lane APFS clonefile() staging
        defer { onSyncProgress?(profile.id, nil) }
        let quarantinedSet = Set(stateDB.quarantinedItems(for: profile.id).map { $0.relPath })
        let baselineMap = Dictionary(uniqueKeysWithValues: baselines.map { ($0.relPath, $0) })

        // Pre-filter changed files using fast (size + mtime) check BEFORE hashing or emitting progress
        var changedFiles: [(relPath: String, url: URL, size: Int64, mtime: TimeInterval, baseline: SyncBaselineRecord?)] = []
        for (relPath, localURL) in localFiles.sorted(by: { $0.key < $1.key }) {
            if quarantinedSet.contains(relPath) { continue }
            guard let (size, mtime) = try? FileSafety.fileSizeAndMtime(of: localURL) else { continue }
            let baseline = baselineMap[relPath]
            if let b = baseline, b.lastSyncedSize == size && abs(b.lastSyncedMtime - mtime) < 1.0 {
                continue
            }
            changedFiles.append((relPath, localURL, size, mtime, baseline))
        }

        let totalCandidates = max(1, changedFiles.count + pendingDeletes.count)
        var processedCount = 0
        for item in changedFiles {
            let relPath = item.relPath
            let localURL = item.url
            let size = item.size
            let mtime = item.mtime
            let baseline = item.baseline

            processedCount += 1
            onSyncProgress?(profile.id, SyncProgressInfo(
                profileId: profile.id,
                completed: processedCount - 1,
                total: totalCandidates,
                currentFile: (relPath as NSString).lastPathComponent
            ))
            if FileSafety.isFileOpenForWriting(at: localURL) { continue }

            let localHash = (try? FileSafety.md5Hex(of: localURL))
            if let b = baseline, let bh = b.lastSyncedHash, let lh = localHash,
               bh == lh && b.lastSyncedSize == size {
                // Content unchanged even though mtime shifted; refresh baseline mtime and skip upload
                try? stateDB.upsertBaseline(profileId: profile.id, relPath: relPath, hash: lh, mtime: mtime, size: size)
                continue
            }

            if profile.dryRun {
                report.uploadedCount += 1
                continue
            }

            try? stateDB.enqueueItem(profileId: profile.id, relPath: relPath, action: "UPLOAD")
            onQueueChange?()

            // Multi-Mac Conflict Check against remote & baseline
            var backupDirForUpload: String? = nil
            do {
                if let remoteMeta = try await eng.statRemote(profile: profile, relPath: relPath) {
                    let remoteDiverged: Bool = {
                        if let b = baseline {
                            if let bh = b.lastSyncedHash, let rh = remoteMeta.md5 {
                                return bh.lowercased() != rh.lowercased()
                            }
                            return remoteMeta.sizeBytes != b.lastSyncedSize || remoteMeta.mtime > b.lastSyncedMtime + 1.0
                        } else {
                            // No baseline on this Mac, yet remote already exists with different content
                            if let lh = localHash, let rh = remoteMeta.md5 {
                                return lh.lowercased() != rh.lowercased()
                            }
                            return remoteMeta.sizeBytes != size
                        }
                    }()

                    if remoteDiverged {
                        backupDirForUpload = backupDirectoryPath()
                        report.backedUpCount += 1
                        stateDB.appendAuditLog(
                            profileId: profile.id,
                            level: "WARN",
                            action: "CONFLICT_BACKUP",
                            message: "Remote diverged for \(relPath); preserving previous remote version in \(backupDirForUpload!)"
                        )
                        onNotification?(
                            "SafeSyncMac — Conflitto preservato",
                            "Il file \(relPath) è stato modificato su un altro Mac: versione remota salvata in \(backupDirForUpload!)."
                        )
                    }
                }

                // Heavy Lane APFS CoW staging via clonefile()
                let isHeavy = size > profile.heavyThresholdBytes
                var uploadSourceURL = localURL
                var stagedURL: URL? = nil
                if isHeavy {
                    let stagingDir = rootURL.appendingPathComponent(FileSafety.stagingDirName, isDirectory: true)
                    let dst = stagingDir.appendingPathComponent("stage_\(UUID().uuidString)_\(localURL.lastPathComponent)")
                    try FileSafety.cloneForStaging(from: localURL, to: dst)
                    uploadSourceURL = dst
                    stagedURL = dst
                }
                defer {
                    if let s = stagedURL {
                        unlink(s.path)
                    }
                }

                let uploadedMeta = try await eng.uploadFile(
                    profile: profile,
                    localFile: uploadSourceURL,
                    relPath: relPath,
                    backupDir: backupDirForUpload,
                    dryRun: false,
                    isHeavy: isHeavy
                )

                try stateDB.upsertBaseline(
                    profileId: profile.id,
                    relPath: relPath,
                    hash: uploadedMeta.md5 ?? localHash,
                    mtime: mtime,
                    size: size
                )
                try stateDB.markQueueItemCompleted(profileId: profile.id, relPath: relPath)
                report.uploadedCount += 1
                onQueueChange?()
            } catch let err as SyncEngineError {
                if case .authExpired = err {
                    pauseProfile(id: profile.id, status: .authExpired, reason: err.localizedDescription)
                    report.abortedReason = err.localizedDescription
                    report.authExpired = true
                    return report
                }
                let qStatus = (try? stateDB.recordQueueFailure(profileId: profile.id, relPath: relPath, error: err.localizedDescription)) ?? .pending
                if qStatus == .quarantined {
                    report.quarantinedCount += 1
                }
                onQueueChange?()
            } catch {
                let qStatus = (try? stateDB.recordQueueFailure(profileId: profile.id, relPath: relPath, error: error.localizedDescription)) ?? .pending
                if qStatus == .quarantined {
                    report.quarantinedCount += 1
                }
                onQueueChange?()
            }
        }

        // 7. Execute remote deletions (within maxDelete)
        for relPath in pendingDeletes {
            processedCount += 1
            onSyncProgress?(profile.id, SyncProgressInfo(
                profileId: profile.id,
                completed: processedCount - 1,
                total: totalCandidates,
                currentFile: (relPath as NSString).lastPathComponent
            ))
            if profile.dryRun {
                continue
            }
            do {
                try await eng.deleteRemote(profile: profile, relPath: relPath, dryRun: false)
                try stateDB.deleteBaseline(profileId: profile.id, relPath: relPath)
                report.deletedCount += 1
            } catch let err as SyncEngineError {
                if case .authExpired = err {
                    pauseProfile(id: profile.id, status: .authExpired, reason: err.localizedDescription)
                    report.abortedReason = err.localizedDescription
                    report.authExpired = true
                    return report
                }
                _ = try? stateDB.recordQueueFailure(profileId: profile.id, relPath: relPath, error: err.localizedDescription)
            } catch {
                _ = try? stateDB.recordQueueFailure(profileId: profile.id, relPath: relPath, error: error.localizedDescription)
            }
        }

        setStatus(.idle, for: profile.id)
        onQueueChange?()
        return report
    }

    public func retryQuarantined(profileId: String, relPath: String) async throws -> SyncCycleReport {
        try stateDB.retryQuarantinedItem(profileId: profileId, relPath: relPath)
        return try await runSyncCycle(for: profileId)
    }

    /// Priority upload for Finder "Copia link Cloud" when a real local file is not yet on the remote.
    public func ensureUploadedForLink(profile: SyncProfile, relPath: String) async throws -> RemoteItemMeta {
        let eng = engine(for: profile)
        if let existing = try await eng.statRemote(profile: profile, relPath: relPath) {
            return existing
        }
        let localURL = URL(fileURLWithPath: profile.localPath, isDirectory: true).appendingPathComponent(relPath)
        let (size, _) = try FileSafety.fileSizeAndMtime(of: localURL)
        return try await eng.uploadFile(
            profile: profile,
            localFile: localURL,
            relPath: relPath,
            backupDir: nil,
            dryRun: false,
            isHeavy: size > profile.heavyThresholdBytes
        )
    }

    private func backupDirectoryPath() -> String {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        fmt.locale = Locale(identifier: "en_US_POSIX")
        let dateStr = fmt.string(from: Date())
        let safeHost = machineId.replacingOccurrences(of: " ", with: "_")
        return "_SafeSync_Backup/\(dateStr)/\(safeHost)"
    }

    private func enumerateLocalFiles(rootURL: URL, excludes: [String]) -> ([String: URL], Int) {
        var localFiles: [String: URL] = [:]
        var skipped = 0
        if let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: []
        ) {
            for case let url as URL in enumerator {
                let rel = relativePath(of: url, root: rootURL)
                if SyncOrchestrator.shouldIgnorePath(rel, extraExcludes: excludes) {
                    skipped += 1
                    continue
                }
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
                if values?.isRegularFile == true {
                    localFiles[rel] = url
                }
            }
        }
        return (localFiles, skipped)
    }

    private func relativePath(of fileURL: URL, root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let filePath = fileURL.standardizedFileURL.path
        if filePath.hasPrefix(rootPath + "/") {
            return String(filePath.dropFirst(rootPath.count + 1))
        }
        return fileURL.lastPathComponent
    }

    // MARK: - Low-CPU FSEvents Watcher (Lazy: ONLY for enabled profiles)

    public func startWatchersForEnabledProfiles() {
        for profile in configStore.listProfiles() where profile.enabled && profile.autoWatch {
            startWatcher(for: profile)
        }
    }

    public func startWatcher(for profile: SyncProfile) {
        guard profile.enabled, profile.autoWatch, !profile.localPath.isEmpty else { return }
        stopWatcher(for: profile.id)

        let contextBox = WatcherContext(orchestrator: self, profile: profile)
        let unmanaged = Unmanaged.passRetained(contextBox)

        var ctx = FSEventStreamContext(
            version: 0,
            info: unmanaged.toOpaque(),
            retain: nil,
            release: { ptr in
                if let ptr = ptr {
                    Unmanaged<WatcherContext>.fromOpaque(ptr).release()
                }
            },
            copyDescription: nil
        )

        let paths = [profile.localPath] as CFArray
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents)
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            { _, info, numEvents, eventPaths, _, _ in
                guard let info = info else { return }
                let box = Unmanaged<WatcherContext>.fromOpaque(info).takeUnretainedValue()
                let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
                let root = box.standardizedRoot
                var changedRelPaths: [String] = []
                for i in 0..<min(numEvents, paths.count) {
                    let full = paths[i]
                    let rel = full.hasPrefix(root + "/") ? String(full.dropFirst(root.count + 1)) : (full as NSString).lastPathComponent
                    // Drop ignored paths INSIDE callback before allocating items or touching SQLite
                    if !SyncOrchestrator.shouldIgnorePath(rel, extraExcludes: box.excludes) {
                        changedRelPaths.append(rel)
                    }
                }
                if !changedRelPaths.isEmpty {
                    box.orchestrator?.scheduleDebouncedSync(profileId: box.profileId, changedRelPaths: changedRelPaths)
                }
            },
            &ctx,
            paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            3.0,
            flags
        ) else {
            unmanaged.release()
            return
        }

        FSEventStreamSetDispatchQueue(stream, fsEventQueue)
        FSEventStreamStart(stream)

        stateLock.lock()
        activeStreams[profile.id] = stream
        stateLock.unlock()
    }

    public func stopWatcher(for profileId: String) {
        stateLock.lock()
        let stream = activeStreams.removeValue(forKey: profileId)
        let timer = debounceTimers.removeValue(forKey: profileId)
        stateLock.unlock()

        timer?.cancel()
        if let s = stream {
            FSEventStreamStop(s)
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
        }
    }

    public func stopAllWatchers() {
        stateLock.lock()
        let ids = Array(activeStreams.keys)
        stateLock.unlock()
        for id in ids {
            stopWatcher(for: id)
        }
    }

    private func scheduleDebouncedSync(profileId: String, changedRelPaths: [String]) {
        stateLock.lock()
        var set = pendingChangedPaths[profileId] ?? Set<String>()
        for rel in changedRelPaths {
            set.insert(rel)
        }
        pendingChangedPaths[profileId] = set
        debounceTimers[profileId]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            let batch = self.pendingChangedPaths.removeValue(forKey: profileId)
            self.stateLock.unlock()
            Task.detached(priority: .utility) {
                // Only sync the specific files that changed instead of rescanning the entire folder
                _ = try? await self.runSyncCycle(for: profileId, onlyRelPaths: batch)
            }
        }
        debounceTimers[profileId] = work
        stateLock.unlock()
        fsEventQueue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}

private final class WatcherContext {
    weak var orchestrator: SyncOrchestrator?
    let profileId: String
    let standardizedRoot: String
    let excludes: [String]

    init(orchestrator: SyncOrchestrator, profile: SyncProfile) {
        self.orchestrator = orchestrator
        self.profileId = profile.id
        self.standardizedRoot = ConfigStore.standardizePath(profile.localPath)
        self.excludes = profile.excludes
    }
}
