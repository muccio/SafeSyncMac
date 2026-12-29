import Foundation
@testable import SafeSyncMac

final class MockRemoteStore {
    struct StoredObject {
        var data: Data
        var meta: RemoteItemMeta
    }

    private let lock = NSLock()
    var objects: [String: StoredObject] = [:] // key: "<remoteName>::<relPath>"
    var backups: [String: StoredObject] = [:] // key: "<backupDir>/<relPath>"
    var uploadCalls: Int = 0
    var downloadCalls: Int = 0
    var deleteCalls: Int = 0
    var uploadDelayNs: UInt64 = 0
    var failProfileIDs: Set<String> = []
    var onUploadStarted: ((String, URL) -> Void)?

    private func key(_ remoteName: String, _ relPath: String) -> String {
        "\(remoteName)::\(relPath)"
    }

    func get(remoteName: String, relPath: String) -> StoredObject? {
        lock.lock()
        defer { lock.unlock() }
        return objects[key(remoteName, relPath)]
    }

    func put(
        profile: SyncProfile,
        relPath: String,
        data: Data,
        md5: String?,
        mtime: TimeInterval,
        backupDir: String?
    ) -> RemoteItemMeta {
        lock.lock()
        defer { lock.unlock() }
        let k = key(profile.remoteName, relPath)
        if let bdir = backupDir, let existing = objects[k] {
            backups["\(bdir)/\(relPath)"] = existing
        }
        let remoteID: String = (profile.engine == .mega)
            ? "H\(UUID().uuidString.prefix(8))"
            : "gd_\(UUID().uuidString.prefix(12))"
        let meta = RemoteItemMeta(
            remotePath: relPath,
            remoteID: remoteID,
            sizeBytes: Int64(data.count),
            md5: profile.engine == .rcloneGDrive ? md5 : nil,
            mtime: mtime,
            isDir: false
        )
        objects[k] = StoredObject(data: data, meta: meta)
        uploadCalls += 1
        return meta
    }

    func delete(remoteName: String, relPath: String) {
        lock.lock()
        defer { lock.unlock() }
        objects.removeValue(forKey: key(remoteName, relPath))
        deleteCalls += 1
    }

    func incrementDownload() {
        lock.lock()
        downloadCalls += 1
        lock.unlock()
    }

    func list(remoteName: String) -> [RemoteItemMeta] {
        lock.lock()
        defer { lock.unlock() }
        let prefix = "\(remoteName)::"
        return objects.filter { $0.key.hasPrefix(prefix) }.map { $0.value.meta }
    }

    func shouldFail(profileId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return failProfileIDs.contains(profileId)
    }

    func setFail(profileId: String, fail: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if fail { failProfileIDs.insert(profileId) } else { failProfileIDs.remove(profileId) }
    }

    func backupCount() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return backups.count
    }

    func allBackups() -> [String: StoredObject] {
        lock.lock()
        defer { lock.unlock() }
        return backups
    }
}

final class MockSyncEngine: SyncEngineProtocol {
    let engineType: SyncEngineType
    let store: MockRemoteStore

    init(engineType: SyncEngineType, store: MockRemoteStore) {
        self.engineType = engineType
        self.store = store
    }

    func statRemote(profile: SyncProfile, relPath: String) async throws -> RemoteItemMeta? {
        if store.shouldFail(profileId: profile.id) {
            throw SyncEngineError.networkFailure("Simulated network drop on statRemote")
        }
        return store.get(remoteName: profile.remoteName, relPath: relPath)?.meta
    }

    func listRemote(profile: SyncProfile) async throws -> [RemoteItemMeta] {
        if store.shouldFail(profileId: profile.id) {
            throw SyncEngineError.networkFailure("Simulated network drop on listRemote")
        }
        return store.list(remoteName: profile.remoteName)
    }

    func uploadFile(
        profile: SyncProfile,
        localFile: URL,
        relPath: String,
        backupDir: String?,
        dryRun: Bool,
        isHeavy: Bool
    ) async throws -> RemoteItemMeta {
        if store.shouldFail(profileId: profile.id) {
            throw SyncEngineError.networkFailure("Simulated network drop mid-transfer")
        }
        store.onUploadStarted?(relPath, localFile)
        if store.uploadDelayNs > 0 {
            try await Task.sleep(nanoseconds: store.uploadDelayNs)
        }
        let data = try Data(contentsOf: localFile)
        let (_, mtime) = try FileSafety.fileSizeAndMtime(of: localFile)
        let md5 = try FileSafety.md5Hex(of: localFile)
        if dryRun {
            return RemoteItemMeta(remotePath: relPath, remoteID: nil, sizeBytes: Int64(data.count), md5: md5, mtime: mtime)
        }
        return store.put(profile: profile, relPath: relPath, data: data, md5: md5, mtime: mtime, backupDir: backupDir)
    }

    func downloadFile(
        profile: SyncProfile,
        relPath: String,
        toLocalFile: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws {
        if store.shouldFail(profileId: profile.id) {
            throw SyncEngineError.networkFailure("Simulated network drop on download")
        }
        guard let obj = store.get(remoteName: profile.remoteName, relPath: relPath) else {
            throw SyncEngineError.remoteNotFound(relPath)
        }
        store.incrementDownload()
        progress?(0.5)
        try obj.data.write(to: toLocalFile)
        progress?(1.0)
    }

    func deleteRemote(profile: SyncProfile, relPath: String, dryRun: Bool) async throws {
        if store.shouldFail(profileId: profile.id) {
            throw SyncEngineError.networkFailure("Simulated network drop on delete")
        }
        if dryRun { return }
        store.delete(remoteName: profile.remoteName, relPath: relPath)
    }

    func createShareLink(profile: SyncProfile, relPath: String, remoteID: String?) async throws -> URL {
        switch profile.engine {
        case .mega:
            return URL(string: "https://mega.nz/file/\(remoteID ?? "mockhandle")")!
        case .rcloneGDrive:
            return URL(string: "https://drive.google.com/file/d/\(remoteID ?? "mockid")/view?usp=sharing")!
        }
    }

    func webURL(profile: SyncProfile, relPath: String, remoteID: String?) -> URL? {
        switch profile.engine {
        case .mega:
            return URL(string: "https://mega.nz/fm/\(remoteID ?? "")")
        case .rcloneGDrive:
            var comps = URLComponents(string: "https://drive.google.com/file/d/\(remoteID ?? "unknown")/view")!
            comps.queryItems = [URLQueryItem(name: "authuser", value: profile.accountEmail)]
            return comps.url
        }
    }
}

struct MockRunningAppProvider: RunningAppProvider {
    let apps: [RunningAppInfo]
    func runningApplications() -> [RunningAppInfo] { apps }
}
