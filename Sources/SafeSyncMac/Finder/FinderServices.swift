import Foundation
import AppKit

public enum FinderServiceError: Error, LocalizedError, Equatable {
    case noMatchingProfile(path: String)
    case invalidStub(path: String)

    public var errorDescription: String? {
        switch self {
        case .noMatchingProfile(let p):
            return "Nessun profilo SafeSyncMac configurato per '\(p)'."
        case .invalidStub(let p):
            return "File .cloudstub non valido: \(p)"
        }
    }
}

public final class FinderServicesHandler: NSObject {
    private let orchestrator: SyncOrchestrator

    public init(orchestrator: SyncOrchestrator) {
        self.orchestrator = orchestrator
        super.init()
    }

    /// Resolves the matching profile and relative path for either a real file or a `.cloudstub`.
    public func resolveProfileAndRelPath(for fileURL: URL) throws -> (profile: SyncProfile, relPath: String, stubPayload: CloudStubPayload?) {
        if fileURL.pathExtension == CloudStubManager.stubExtension {
            let payload = try CloudStubManager.readStub(at: fileURL)
            if let prof = orchestrator.configStore.profile(id: payload.profileId) {
                return (prof, payload.remotePath, payload)
            }
            throw FinderServiceError.noMatchingProfile(path: fileURL.path)
        }

        let target = ConfigStore.standardizePath(fileURL.path)
        let profiles = orchestrator.configStore.listProfiles()
            .filter { !$0.localPath.isEmpty }
            .sorted { ConfigStore.standardizePath($0.localPath).count > ConfigStore.standardizePath($1.localPath).count }

        for prof in profiles {
            let root = ConfigStore.standardizePath(prof.localPath)
            if target == root {
                return (prof, "", nil)
            }
            if target.hasPrefix(root + "/") {
                let rel = String(target.dropFirst(root.count + 1))
                return (prof, rel, nil)
            }
        }
        throw FinderServiceError.noMatchingProfile(path: fileURL.path)
    }

    /// Programmatic "Copia link Cloud" — works directly from `.cloudstub` with 0 downloads!
    public func copyCloudLink(for fileURL: URL) async throws -> URL {
        let (profile, relPath, stub) = try resolveProfileAndRelPath(for: fileURL)
        let eng = orchestrator.engine(for: profile)
        let remoteID: String?
        if let stub = stub {
            // Directly from .cloudstub with 0 downloads
            remoteID = stub.remoteId
        } else {
            let meta = try await orchestrator.ensureUploadedForLink(profile: profile, relPath: relPath)
            remoteID = meta.remoteID
        }
        let shareURL = try await eng.createShareLink(profile: profile, relPath: relPath, remoteID: remoteID)
        await MainActor.run {
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(shareURL.absoluteString, forType: .string)
        }
        return shareURL
    }

    /// Programmatic "Apri sul Web" — returns `?authuser=<email>` for Google Drive profiles.
    public func webURL(for fileURL: URL) async throws -> URL {
        let (profile, relPath, stub) = try resolveProfileAndRelPath(for: fileURL)
        let eng = orchestrator.engine(for: profile)
        let remoteID: String?
        if let stub = stub {
            remoteID = stub.remoteId
        } else {
            remoteID = (try? await eng.statRemote(profile: profile, relPath: relPath))?.remoteID
        }
        guard let url = eng.webURL(profile: profile, relPath: relPath, remoteID: remoteID) else {
            throw SyncEngineError.unsupportedOperation("No web URL available for \(relPath)")
        }
        return url
    }

    public func dehydrate(fileURL: URL) async throws -> URL {
        let (profile, relPath, _) = try resolveProfileAndRelPath(for: fileURL)
        let eng = orchestrator.engine(for: profile)
        return try await orchestrator.stubManager.dehydrate(
            profile: profile,
            relPath: relPath,
            engine: eng,
            stateDB: orchestrator.stateDB,
            locksDirectory: orchestrator.configStore.locksDirectory
        )
    }

    /// Supports dehydrating either a single file or every eligible file inside a folder recursively.
    public func dehydrateItemOrFolder(at url: URL) async throws -> Int {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw CloudStubError.localFileMissing(url.path)
        }
        if !isDir.boolValue {
            _ = try await dehydrate(fileURL: url)
            return 1
        }
        let (profile, _, _) = try resolveProfileAndRelPath(for: url)
        guard profile.supportsCloudStubs, profile.mode != .bidirectionalActive else {
            throw CloudStubError.blockedInBidirectionalMode
        }
        let rootURL = URL(fileURLWithPath: profile.localPath, isDirectory: true)
        let eng = orchestrator.engine(for: profile)
        let filesToDehydrate = collectRegularFiles(in: url, profileRoot: rootURL, excludes: profile.excludes)
        var count = 0
        var touchedFolders = Set<URL>([url.standardizedFileURL])
        for rel in filesToDehydrate {
            let stubURL = try await orchestrator.stubManager.dehydrate(
                profile: profile,
                relPath: rel,
                engine: eng,
                stateDB: orchestrator.stateDB,
                locksDirectory: orchestrator.configStore.locksDirectory
            )
            touchedFolders.insert(stubURL.deletingLastPathComponent().standardizedFileURL)
            count += 1
        }
        if count > 0 {
            for folder in touchedFolders {
                await orchestrator.stubManager.applyCloudFolderBadge(to: folder)
            }
        }
        return count
    }

    public func hydrate(stubURL: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        let (profile, _, _) = try resolveProfileAndRelPath(for: stubURL)
        let eng = orchestrator.engine(for: profile)
        return try await orchestrator.stubManager.hydrate(
            stubURL: stubURL,
            profile: profile,
            engine: eng,
            stateDB: orchestrator.stateDB,
            locksDirectory: orchestrator.configStore.locksDirectory,
            progress: progress
        )
    }

    /// Supports hydrating either a single `.cloudstub` or all `.cloudstub` files inside a folder recursively.
    public func hydrateItemOrFolder(at url: URL) async throws -> Int {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw CloudStubError.localFileMissing(url.path)
        }
        if !isDir.boolValue {
            _ = try await hydrate(stubURL: url)
            return 1
        }
        let stubs = collectStubFiles(in: url)
        var count = 0
        var touchedFolders = Set<URL>([url.standardizedFileURL])
        for stubURL in stubs {
            touchedFolders.insert(stubURL.deletingLastPathComponent().standardizedFileURL)
            _ = try await hydrate(stubURL: stubURL)
            count += 1
        }
        for folder in touchedFolders {
            await orchestrator.stubManager.refreshFolderBadge(at: folder)
        }
        return count
    }

    private func collectRegularFiles(in folderURL: URL, profileRoot: URL, excludes: [String]) -> [String] {
        let rootPath = profileRoot.standardizedFileURL.path
        var results: [String] = []
        guard let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else { return results }
        for case let itemURL as URL in enumerator {
            let full = itemURL.standardizedFileURL.path
            guard full.hasPrefix(rootPath + "/") else { continue }
            let rel = String(full.dropFirst(rootPath.count + 1))
            if SyncOrchestrator.shouldIgnorePath(rel, extraExcludes: excludes) { continue }
            if (try? itemURL.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                results.append(rel)
            }
        }
        return results.sorted()
    }

    private func collectStubFiles(in folderURL: URL) -> [URL] {
        var results: [URL] = []
        guard let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else { return results }
        for case let itemURL as URL in enumerator {
            if itemURL.pathExtension == CloudStubManager.stubExtension {
                results.append(itemURL)
            }
        }
        return results.sorted { $0.path < $1.path }
    }

    // MARK: - macOS NSServices entry points

    private func extractURLs(from pboard: NSPasteboard) -> [URL] {
        (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    @MainActor
    private func showUserAlert(title: String, message: String, isError: Bool) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = isError ? .warning : .informational
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc public func copyCloudLink(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let url = extractURLs(from: pboard).first else { return }
        Task {
            do {
                let link = try await self.copyCloudLink(for: url)
                await self.showUserAlert(title: "Link Cloud copiato", message: link.absoluteString, isError: false)
            } catch {
                await self.showUserAlert(title: "Copia link Cloud fallita", message: error.localizedDescription, isError: true)
            }
        }
    }

    @objc public func openOnWeb(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let url = extractURLs(from: pboard).first else { return }
        Task {
            do {
                let web = try await self.webURL(for: url)
                await MainActor.run {
                    _ = NSWorkspace.shared.open(web)
                }
            } catch {
                await self.showUserAlert(title: "Apri sul Web fallito", message: error.localizedDescription, isError: true)
            }
        }
    }

    @objc public func dehydrateToCloudOnly(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = extractURLs(from: pboard)
        Task {
            var succeeded = 0
            var lastErr: String? = nil
            for u in urls {
                do {
                    succeeded += try await self.dehydrateItemOrFolder(at: u)
                } catch {
                    lastErr = error.localizedDescription
                }
            }
            if let err = lastErr {
                await self.showUserAlert(
                    title: "Libera spazio locale (Solo Cloud)",
                    message: "\(err)\n\nSuggerimento: su MEGA i file .cloudstub sono consentiti solo nei profili in modalità 'Archivio Offload (Solo Cloud)' (puoi cambiarla in Impostazioni → Profili).",
                    isError: true
                )
            } else if succeeded > 0 {
                await self.showUserAlert(
                    title: "Spazio locale liberato",
                    message: "\(succeeded) file convertito/i in .cloudstub (Solo Cloud).",
                    isError: false
                )
            } else {
                await self.showUserAlert(
                    title: "Nessun file da convertire",
                    message: "La cartella selezionata non contiene file locali da convertire in Solo Cloud.",
                    isError: false
                )
            }
        }
    }

    @objc public func hydrateNow(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = extractURLs(from: pboard)
        Task {
            var succeeded = 0
            var lastErr: String? = nil
            for u in urls {
                do {
                    succeeded += try await self.hydrateItemOrFolder(at: u)
                } catch {
                    lastErr = error.localizedDescription
                }
            }
            if let err = lastErr {
                await self.showUserAlert(title: "Scarica ora fallito", message: err, isError: true)
            } else if succeeded > 0 {
                await self.showUserAlert(
                    title: "Scaricamento completato",
                    message: "\(succeeded) file ripristinato/i in locale.",
                    isError: false
                )
            }
        }
    }
}
