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
                    _ = try await self.dehydrate(fileURL: u)
                    succeeded += 1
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
            }
        }
    }

    @objc public func hydrateNow(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = extractURLs(from: pboard)
        Task {
            var lastErr: String? = nil
            for u in urls {
                do {
                    _ = try await self.hydrate(stubURL: u)
                } catch {
                    lastErr = error.localizedDescription
                }
            }
            if let err = lastErr {
                await self.showUserAlert(title: "Scarica ora fallito", message: err, isError: true)
            }
        }
    }
}
