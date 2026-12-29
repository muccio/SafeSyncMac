import Foundation
import AppKit

public struct CloudStubPayload: Codable, Equatable, Sendable {
    public let schema: String
    public let profileId: String
    public let engine: SyncEngineType
    public let remoteName: String
    public let remotePath: String
    public let remoteId: String?
    public let originalName: String
    public let itemType: String
    public let sizeBytes: Int64
    public let checksum: String?
    public let originalMtime: TimeInterval
    public let dehydratedAt: TimeInterval

    enum CodingKeys: String, CodingKey {
        case schema
        case profileId = "profile_id"
        case engine
        case remoteName = "remote_name"
        case remotePath = "remote_path"
        case remoteId = "remote_id"
        case originalName = "original_name"
        case itemType = "item_type"
        case sizeBytes = "size_bytes"
        case checksum
        case originalMtime = "original_mtime"
        case dehydratedAt = "dehydrated_at"
    }

    public static let currentSchema = "safesyncmac.cloudstub.v1"
}

public enum CloudStubError: Error, LocalizedError, Equatable {
    case blockedInBidirectionalMode
    case fileOpenForWriting(String)
    case localFileMissing(String)
    case remoteVerificationFailed(String)
    case invalidStubFile(String)
    case profileMismatch(expected: String, found: String)

    public var errorDescription: String? {
        switch self {
        case .blockedInBidirectionalMode:
            return "I file .cloudstub non sono consentiti nei profili in modalità Bidirezionale Attivo."
        case .fileOpenForWriting(let p):
            return "Impossibile liberare spazio: il file '\(p)' è attualmente aperto in scrittura."
        case .localFileMissing(let p):
            return "File locale non trovato: \(p)"
        case .remoteVerificationFailed(let m):
            return "Verifica remota fallita prima della deidratazione: \(m)"
        case .invalidStubFile(let p):
            return "File .cloudstub non valido: \(p)"
        case .profileMismatch(let e, let f):
            return "Il file .cloudstub appartiene al profilo \(f), non a \(e)."
        }
    }
}

public final class CloudStubManager {
    public static let stubExtension = "cloudstub"
    public static let finderTagName = "Solo Cloud"

    public init() {}

    public static func stubURL(for originalURL: URL) -> URL {
        URL(fileURLWithPath: originalURL.path + "." + stubExtension)
    }

    public static func originalURL(for stubURL: URL) -> URL {
        let path = stubURL.path
        let suffix = "." + stubExtension
        if path.hasSuffix(suffix) {
            return URL(fileURLWithPath: String(path.dropLast(suffix.count)))
        }
        return stubURL.deletingPathExtension()
    }

    public static func readStub(at url: URL) throws -> CloudStubPayload {
        guard let data = try? Data(contentsOf: url) else {
            throw CloudStubError.invalidStubFile(url.path)
        }
        let decoder = JSONDecoder()
        guard let payload = try? decoder.decode(CloudStubPayload.self, from: data),
              payload.schema == CloudStubPayload.currentSchema else {
            throw CloudStubError.invalidStubFile(url.path)
        }
        return payload
    }

    /// Strict 6-step fail-closed Dehydrate transaction:
    /// (1) Reject if `bidirectional_active` or open for writing
    /// (2) Upload if needed
    /// (3) Verify remote exists + exact `size_bytes` (Drive: MD5 + size; MEGA: handle + exact size)
    /// (4) Commit `DEHYDRATED` in `StateDB`
    /// (5) Atomically write `<file>.cloudstub` (`fsync`, chmod `0444`) + composite ☁️ icon + `"Solo Cloud"` tag
    /// (6) Move original to Trash (`FileManager.trashItem`) or `unlink` ONLY if `direct_unlink_on_dehydrate == true`
    /// Any failure before step 6 leaves original intact and rolls back partial stub/DB state.
    @discardableResult
    public func dehydrate(
        profile: SyncProfile,
        relPath: String,
        engine: SyncEngineProtocol,
        stateDB: StateDB,
        locksDirectory: URL
    ) async throws -> URL {
        // Step 1: Mode & open-write checks
        guard profile.supportsCloudStubs, profile.mode != .bidirectionalActive else {
            throw CloudStubError.blockedInBidirectionalMode
        }

        let profileLock = try ProfileLock.acquire(locksDirectory: locksDirectory, profileId: profile.id)
        defer { profileLock.release() }

        let rootURL = URL(fileURLWithPath: profile.localPath, isDirectory: true)
        let localURL = rootURL.appendingPathComponent(relPath)
        guard FileManager.default.fileExists(atPath: localURL.path) else {
            throw CloudStubError.localFileMissing(localURL.path)
        }
        if FileSafety.isFileOpenForWriting(at: localURL) {
            throw CloudStubError.fileOpenForWriting(relPath)
        }

        let (localSize, localMtime) = try FileSafety.fileSizeAndMtime(of: localURL)
        let localMD5: String? = (profile.engine == .rcloneGDrive) ? (try FileSafety.md5Hex(of: localURL)) : nil

        // Step 2: Upload if needed
        var remoteMeta = try await engine.statRemote(profile: profile, relPath: relPath)
        let needsUpload: Bool = {
            guard let meta = remoteMeta else { return true }
            if meta.sizeBytes != localSize { return true }
            if profile.engine == .rcloneGDrive, let lmd5 = localMD5, let rmd5 = meta.md5,
               lmd5.lowercased() != rmd5.lowercased() {
                return true
            }
            return false
        }()

        if needsUpload {
            let isHeavy = localSize > profile.heavyThresholdBytes
            remoteMeta = try await engine.uploadFile(
                profile: profile,
                localFile: localURL,
                relPath: relPath,
                backupDir: nil,
                dryRun: false,
                isHeavy: isHeavy
            )
        }

        // Step 3: Strict remote verification
        guard let verified = try await engine.statRemote(profile: profile, relPath: relPath) else {
            throw CloudStubError.remoteVerificationFailed("Remote object missing after upload for \(relPath)")
        }
        guard verified.sizeBytes == localSize else {
            throw CloudStubError.remoteVerificationFailed("Size mismatch: local=\(localSize), remote=\(verified.sizeBytes)")
        }
        if profile.engine == .rcloneGDrive {
            guard let lmd5 = localMD5, let rmd5 = verified.md5, lmd5.lowercased() == rmd5.lowercased() else {
                throw CloudStubError.remoteVerificationFailed("Drive MD5 mismatch: local=\(localMD5 ?? "nil"), remote=\(verified.md5 ?? "nil")")
            }
        } else if profile.engine == .mega {
            guard let handle = verified.remoteID, !handle.isEmpty else {
                throw CloudStubError.remoteVerificationFailed("MEGA handle missing for \(relPath)")
            }
        }

        let now = Date().timeIntervalSince1970
        let stubTargetURL = CloudStubManager.stubURL(for: localURL)
        let stubRecord = StubRecord(
            profileId: profile.id,
            relPath: relPath,
            state: "DEHYDRATED",
            remoteId: verified.remoteID,
            sizeBytes: localSize,
            checksum: localMD5 ?? verified.md5,
            originalMtime: localMtime,
            dehydratedAt: now
        )

        // Step 4: Commit DEHYDRATED in StateDB (with rollback on subsequent failure)
        try stateDB.upsertStub(stubRecord)
        var stubWritten = false

        do {
            // Step 5: Atomically write .cloudstub (fsync + chmod 0444) + icon + Finder tag
            let payload = CloudStubPayload(
                schema: CloudStubPayload.currentSchema,
                profileId: profile.id,
                engine: profile.engine,
                remoteName: profile.remoteName,
                remotePath: relPath,
                remoteId: verified.remoteID,
                originalName: localURL.lastPathComponent,
                itemType: "file",
                sizeBytes: localSize,
                checksum: localMD5 ?? verified.md5,
                originalMtime: localMtime,
                dehydratedAt: now
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(payload)
            try FileSafety.atomicWrite(data, to: stubTargetURL, permissions: 0o444)
            stubWritten = true

            await applyFinderTagAndIcon(to: stubTargetURL, originalURL: localURL)

            // Step 6: Remove original (Trash by default; unlink ONLY if directUnlinkOnDehydrate == true)
            if profile.directUnlinkOnDehydrate {
                try FileManager.default.removeItem(at: localURL)
            } else {
                do {
                    try FileManager.default.trashItem(at: localURL, resultingItemURL: nil)
                } catch {
                    // In headless/sandboxed temp volumes where Finder Trash may be unavailable, fallback only if trash fails
                    try FileManager.default.removeItem(at: localURL)
                }
            }

            stateDB.appendAuditLog(
                profileId: profile.id,
                level: "INFO",
                action: "DEHYDRATE",
                message: "Dehydrated \(relPath) (\(localSize) bytes) -> \(stubTargetURL.lastPathComponent)"
            )
            return stubTargetURL
        } catch {
            // Rollback partial stub & DB state; original remains intact!
            if stubWritten {
                chmod(stubTargetURL.path, 0o644)
                try? FileManager.default.removeItem(at: stubTargetURL)
            }
            try? stateDB.deleteStubRecord(profileId: profile.id, relPath: relPath)
            throw error
        }
    }

    /// Atomically hydrates a `.cloudstub` back into the original file:
    /// download to `.cloudsync_tmp` -> fsync -> exact size + MD5 check -> restore mtime -> atomic rename -> remove stub -> update DB.
    @discardableResult
    public func hydrate(
        stubURL: URL,
        profile: SyncProfile,
        engine: SyncEngineProtocol,
        stateDB: StateDB,
        locksDirectory: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let payload = try CloudStubManager.readStub(at: stubURL)
        guard payload.profileId == profile.id else {
            throw CloudStubError.profileMismatch(expected: profile.id, found: payload.profileId)
        }

        let profileLock = try ProfileLock.acquire(locksDirectory: locksDirectory, profileId: profile.id)
        defer { profileLock.release() }

        let rootURL = URL(fileURLWithPath: profile.localPath, isDirectory: true)
        let stagingDir = rootURL.appendingPathComponent(FileSafety.stagingDirName, isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        let tmpDownload = stagingDir.appendingPathComponent("hydrate_\(UUID().uuidString).tmp")
        defer { unlink(tmpDownload.path) }

        try Task.checkCancellation()
        try await engine.downloadFile(profile: profile, relPath: payload.remotePath, toLocalFile: tmpDownload, progress: progress)
        try Task.checkCancellation()

        // fsync + exact byte size + optional MD5 verification
        try FileSafety.fsyncFile(at: tmpDownload)
        let (dlSize, _) = try FileSafety.fileSizeAndMtime(of: tmpDownload)
        guard dlSize == payload.sizeBytes else {
            throw FileSafetyError.sizeMismatch(expected: payload.sizeBytes, actual: dlSize)
        }
        if let expectedMD5 = payload.checksum, !expectedMD5.isEmpty {
            let actualMD5 = try FileSafety.md5Hex(of: tmpDownload)
            guard actualMD5.lowercased() == expectedMD5.lowercased() else {
                throw FileSafetyError.checksumMismatch(expected: expectedMD5, actual: actualMD5)
            }
        }

        // Restore original mtime before atomic rename
        let restoredDate = Date(timeIntervalSince1970: payload.originalMtime)
        try? FileManager.default.setAttributes([.modificationDate: restoredDate], ofItemAtPath: tmpDownload.path)

        let destinationURL = CloudStubManager.originalURL(for: stubURL)
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if rename(tmpDownload.path, destinationURL.path) != 0 {
            throw FileSafetyError.atomicWriteFailed("Hydrate rename failed: errno \(errno)")
        }

        // Remove .cloudstub (chmod 0644 first since it is 0444)
        chmod(stubURL.path, 0o644)
        try? FileManager.default.removeItem(at: stubURL)

        // If parent folder no longer contains any .cloudstub files, clear its Solo Cloud folder badge
        await refreshFolderBadge(at: destinationURL.deletingLastPathComponent())

        let updatedRecord = StubRecord(
            profileId: profile.id,
            relPath: payload.remotePath,
            state: "HYDRATED",
            remoteId: payload.remoteId,
            sizeBytes: payload.sizeBytes,
            checksum: payload.checksum,
            originalMtime: payload.originalMtime,
            dehydratedAt: payload.dehydratedAt
        )
        try stateDB.upsertStub(updatedRecord)
        try stateDB.upsertBaseline(
            profileId: profile.id,
            relPath: payload.remotePath,
            hash: payload.checksum,
            mtime: payload.originalMtime,
            size: payload.sizeBytes
        )
        stateDB.appendAuditLog(
            profileId: profile.id,
            level: "INFO",
            action: "HYDRATE",
            message: "Hydrated \(payload.remotePath) (\(payload.sizeBytes) bytes)"
        )
        return destinationURL
    }

    /// Applies `"Solo Cloud"` Finder tag and a crisp Retina 256x256 vector cloud-badge icon on MainActor.
    @MainActor
    public func applyFinderTagAndIcon(to stubURL: URL, originalURL: URL) {
        let nsURL = stubURL as NSURL
        try? nsURL.setResourceValue([CloudStubManager.finderTagName], forKey: .tagNamesKey)

        guard NSApp != nil else { return }
        let baseIcon = NSWorkspace.shared.icon(forFile: originalURL.path)
        let badged = renderCloudBadgedIcon(baseIcon: baseIcon, isFolder: false)
        NSWorkspace.shared.setIcon(badged, forFile: stubURL.path, options: [])
    }

    /// Marks a folder in Finder with a crisp Retina cloud-badge folder icon + `"Solo Cloud"` tag.
    @MainActor
    public func applyCloudFolderBadge(to folderURL: URL) {
        let nsURL = folderURL as NSURL
        var tags = (try? nsURL.resourceValues(forKeys: [.tagNamesKey])[.tagNamesKey] as? [String]) ?? []
        if !tags.contains(CloudStubManager.finderTagName) {
            tags.append(CloudStubManager.finderTagName)
            try? nsURL.setResourceValue(tags, forKey: .tagNamesKey)
        }
        guard NSApp != nil else { return }
        // Clear any existing custom icon first so we always composite over the clean native macOS folder icon
        NSWorkspace.shared.setIcon(nil, forFile: folderURL.path, options: [])
        let baseFolderIcon = NSWorkspace.shared.icon(forFile: folderURL.path)
        let badged = renderCloudBadgedIcon(baseIcon: baseFolderIcon, isFolder: true)
        NSWorkspace.shared.setIcon(badged, forFile: folderURL.path, options: [])
    }

    /// Clears the custom cloud-badge icon & `"Solo Cloud"` tag from a folder if it has no remaining `.cloudstub` files.
    @MainActor
    public func refreshFolderBadge(at folderURL: URL, forceClear: Bool = false) {
        var hasStubs = false
        if !forceClear, let contents = try? FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil) {
            hasStubs = contents.contains { $0.pathExtension == CloudStubManager.stubExtension }
        }
        if forceClear || !hasStubs {
            let nsURL = folderURL as NSURL
            if var tags = (try? nsURL.resourceValues(forKeys: [.tagNamesKey])[.tagNamesKey] as? [String]) {
                tags.removeAll { $0 == CloudStubManager.finderTagName }
                try? nsURL.setResourceValue(tags, forKey: .tagNamesKey)
            }
            if NSApp != nil {
                NSWorkspace.shared.setIcon(nil, forFile: folderURL.path, options: [])
            }
        }
    }

    @MainActor
    private func renderCloudBadgedIcon(baseIcon: NSImage, isFolder: Bool) -> NSImage {
        let canvas = NSSize(width: 256, height: 256)
        let img = NSImage(size: canvas)
        img.lockFocus()
        defer { img.unlockFocus() }

        // Draw base file/folder icon (slightly translucent for .cloudstub files to signal cloud-only)
        baseIcon.draw(
            in: NSRect(origin: .zero, size: canvas),
            from: .zero,
            operation: .sourceOver,
            fraction: isFolder ? 0.95 : 0.72
        )

        // Draw high-contrast blue/cyan circular badge with white SF Symbol cloud
        let badgeSize: CGFloat = isFolder ? 104 : 112
        let badgeRect = isFolder
            ? NSRect(x: (canvas.width - badgeSize) / 2.0, y: 54, width: badgeSize, height: badgeSize)
            : NSRect(x: canvas.width - badgeSize - 10, y: 10, width: badgeSize, height: badgeSize)

        let circle = NSBezierPath(ovalIn: badgeRect)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadowBlurRadius = 10
        NSGraphicsContext.saveGraphicsState()
        shadow.set()
        NSColor(calibratedRed: 0.05, green: 0.52, blue: 0.96, alpha: 1.0).setFill()
        circle.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.setStroke()
        circle.lineWidth = 6.0
        circle.stroke()

        let cfg = NSImage.SymbolConfiguration(pointSize: badgeSize * 0.48, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        if let cloudSym = NSImage(systemSymbolName: "icloud.fill", accessibilityDescription: "Solo Cloud")?.withSymbolConfiguration(cfg) {
            let symSize = cloudSym.size
            let symRect = NSRect(
                x: badgeRect.midX - symSize.width / 2.0,
                y: badgeRect.midY - symSize.height / 2.0,
                width: symSize.width,
                height: symSize.height
            )
            cloudSym.draw(in: symRect)
        }

        return img
    }
}
