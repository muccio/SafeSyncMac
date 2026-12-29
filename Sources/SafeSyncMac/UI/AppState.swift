import Foundation
import AppKit
import Combine
import Darwin

@MainActor
public final class AppState: ObservableObject {
    public let configStore: ConfigStore
    public let stateDB: StateDB
    public let orchestrator: SyncOrchestrator
    public let finderServices: FinderServicesHandler
    public let isTestSandbox: Bool

    @Published public var profiles: [SyncProfile] = []
    @Published public var statuses: [String: ProfileStatus] = [:]
    @Published public var queueItems: [SyncQueueItem] = []
    @Published public var stubs: [StubRecord] = []
    @Published public var settings: AppSettings
    @Published public var lastBannerMessage: String? = nil
    @Published public var hydrateProgress: Double? = nil
    @Published public var hydratingFileName: String? = nil
    @Published public var activeSyncProgress: [String: SyncProgressInfo] = [:]

    private var activeHydrateTask: Task<Void, Never>? = nil
    private var lastProgressUpdate: Date = .distantPast
    private var lastSyncProgressUpdate: Date = .distantPast
    private var lastQueueRefresh: Date = .distantPast
    private var pendingQueueRefreshTask: Task<Void, Never>? = nil

    public init(sandboxDirectory: URL? = nil) {
        self.isTestSandbox = (sandboxDirectory != nil)
        let store = ConfigStore(baseDirectory: sandboxDirectory)
        self.configStore = store
        self.settings = store.getSettings()

        let db: StateDB
        do {
            db = try StateDB(databaseURL: store.stateDBURL)
        } catch {
            let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("safesync_fallback.sqlite")
            db = try! StateDB(databaseURL: fallback)
        }
        self.stateDB = db
        let orch = SyncOrchestrator(configStore: store, stateDB: db)
        self.orchestrator = orch
        self.finderServices = FinderServicesHandler(orchestrator: orch)

        orch.onStatusChange = { [weak self] profileId, status in
            Task { @MainActor in
                self?.statuses[profileId] = status
                if status == .idle {
                    self?.refreshQueueAndStubsNow()
                }
            }
        }
        orch.onQueueChange = { [weak self] in
            Task { @MainActor in
                self?.scheduleThrottledQueueRefresh()
            }
        }
        orch.onSyncProgress = { [weak self] profileId, info in
            Task { @MainActor in
                guard let self = self else { return }
                if let info = info {
                    let now = Date()
                    if info.completed == 0 || info.completed >= info.total || now.timeIntervalSince(self.lastSyncProgressUpdate) >= 0.5 {
                        self.lastSyncProgressUpdate = now
                        self.activeSyncProgress[profileId] = info
                    }
                } else {
                    self.activeSyncProgress.removeValue(forKey: profileId)
                }
            }
        }
        orch.onNotification = { [weak self] title, body in
            Task { @MainActor in
                guard let self = self else { return }
                self.lastBannerMessage = "\(title): \(body)"
            }
        }

        refreshFromDisk()

        // Startup recovery for all profiles with valid local paths
        for p in profiles where !p.localPath.isEmpty {
            _ = orch.runStartupRecovery(for: p)
        }
        // Lazy lifecycle: watchers start ONLY for enabled profiles
        orch.startWatchersForEnabledProfiles()
    }

    public func refreshFromDisk() {
        profiles = configStore.listProfiles()
        settings = configStore.getSettings()
        queueItems = stateDB.allQueueItems()
        stubs = stateDB.stubs()
        for p in profiles {
            if statuses[p.id] == nil {
                statuses[p.id] = p.enabled ? .idle : .paused
            }
        }
    }

    private func refreshQueueAndStubsNow() {
        pendingQueueRefreshTask?.cancel()
        pendingQueueRefreshTask = nil
        lastQueueRefresh = Date()
        queueItems = stateDB.allQueueItems()
        stubs = stateDB.stubs()
    }

    /// Event-driven auto-refresh throttled to <= 2 Hz (0 idle polling timers).
    private func scheduleThrottledQueueRefresh() {
        let elapsed = Date().timeIntervalSince(lastQueueRefresh)
        if elapsed >= 0.5 {
            refreshQueueAndStubsNow()
            return
        }
        if pendingQueueRefreshTask != nil { return }
        let delayNs = UInt64((0.5 - elapsed) * 1_000_000_000)
        pendingQueueRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            self?.refreshQueueAndStubsNow()
        }
    }

    public func toggleProfileEnabled(_ profile: SyncProfile, enable: Bool) {
        if enable {
            do {
                try orchestrator.enableProfile(id: profile.id)
                lastBannerMessage = nil
            } catch {
                lastBannerMessage = error.localizedDescription
            }
        } else {
            orchestrator.pauseProfile(id: profile.id, status: .paused, reason: "Messo in pausa dall'utente")
        }
        refreshFromDisk()
    }

    public func toggleProfileWatcher(_ profile: SyncProfile, autoWatch: Bool) {
        orchestrator.setAutoWatch(profileId: profile.id, enabled: autoWatch)
        refreshFromDisk()
    }

    public func updateProfile(_ profile: SyncProfile) {
        do {
            try configStore.upsertProfile(profile)
            lastBannerMessage = nil
            refreshFromDisk()
        } catch {
            lastBannerMessage = error.localizedDescription
        }
    }

    public func deleteProfile(_ profile: SyncProfile) {
        orchestrator.stopWatcher(for: profile.id)
        try? configStore.deleteProfile(id: profile.id)
        refreshFromDisk()
    }

    public func runSyncNow(profileId: String) {
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            _ = try? await self.orchestrator.runSyncCycle(for: profileId)
            await MainActor.run {
                self.refreshFromDisk()
            }
        }
    }

    public func retryQuarantined(_ item: SyncQueueItem) {
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            _ = try? await self.orchestrator.retryQuarantined(profileId: item.profileId, relPath: item.relPath)
            await MainActor.run {
                self.refreshFromDisk()
            }
        }
    }

    public func importFromHostApps() -> Int {
        let discovered = orchestrator.hostImporter.discoverAllReadOnly()
        var added = 0
        for item in discovered {
            let prof = item.toSafeProfile()
            if !profiles.contains(where: { ConfigStore.standardizePath($0.localPath) == ConfigStore.standardizePath(prof.localPath) }) {
                try? configStore.upsertProfile(prof)
                added += 1
            }
        }
        refreshFromDisk()
        return added
    }

    public func hydrateStubURL(_ url: URL) {
        activeHydrateTask?.cancel()
        hydratingFileName = url.lastPathComponent
        hydrateProgress = 0.05

        activeHydrateTask = Task { [weak self] in
            guard let self = self else { return }
            do {
                _ = try await self.finderServices.hydrate(stubURL: url) { progress in
                    Task { @MainActor in
                        let now = Date()
                        // Throttle UI progress updates to <= 2 Hz
                        if progress >= 1.0 || now.timeIntervalSince(self.lastProgressUpdate) >= 0.5 {
                            self.lastProgressUpdate = now
                            self.hydrateProgress = progress
                        }
                    }
                }
                self.hydratingFileName = nil
                self.hydrateProgress = nil
                self.refreshFromDisk()
            } catch {
                self.hydratingFileName = nil
                self.hydrateProgress = nil
                self.lastBannerMessage = "Errore scaricamento: \(error.localizedDescription)"
            }
        }
    }

    public func cancelHydration() {
        activeHydrateTask?.cancel()
        activeHydrateTask = nil
        hydratingFileName = nil
        hydrateProgress = nil
    }

    public var totalReclaimedMB: Double {
        let totalBytes = stubs.filter { $0.state == "DEHYDRATED" }.reduce(Int64(0)) { $0 + $1.sizeBytes }
        return Double(totalBytes) / (1024.0 * 1024.0)
    }

    public static func currentResidentMemoryMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }
}
