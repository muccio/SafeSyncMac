import Foundation

public enum ConfigValidationError: Error, LocalizedError, Equatable {
    case nestedPathConflict(candidatePath: String, existingProfileName: String, existingPath: String)
    case emptyLocalPath

    public var errorDescription: String? {
        switch self {
        case .nestedPathConflict(let c, let name, let e):
            return "Local path '\(c)' overlaps with profile '\(name)' ('\(e)') on a different account without an exclusion rule."
        case .emptyLocalPath:
            return "Local path cannot be empty when enabling a profile."
        }
    }
}

public final class ConfigStore {
    public let baseDirectory: URL
    public let profilesURL: URL
    public let settingsURL: URL
    public let locksDirectory: URL
    public let stateDBURL: URL

    private let lock = NSLock()
    private var cachedProfiles: [SyncProfile] = []
    private var cachedSettings: AppSettings

    public init(baseDirectory: URL? = nil) {
        let root = baseDirectory ?? ConfigStore.defaultBaseDirectory()
        self.baseDirectory = root
        self.profilesURL = root.appendingPathComponent("profiles.json")
        self.settingsURL = root.appendingPathComponent("settings.json")
        self.locksDirectory = root.appendingPathComponent("locks", isDirectory: true)
        self.stateDBURL = root.appendingPathComponent("state.sqlite")
        self.cachedSettings = AppSettings()

        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: locksDirectory, withIntermediateDirectories: true)
        self.cachedProfiles = (try? loadProfilesFromDisk()) ?? []
        self.cachedSettings = (try? loadSettingsFromDisk()) ?? AppSettings()
    }

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("SafeSyncMac", isDirectory: true)
    }

    private func loadProfilesFromDisk() throws -> [SyncProfile] {
        guard FileManager.default.fileExists(atPath: profilesURL.path) else { return [] }
        let data = try Data(contentsOf: profilesURL)
        let decoder = JSONDecoder()
        return try decoder.decode([SyncProfile].self, from: data)
    }

    private func loadSettingsFromDisk() throws -> AppSettings {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else { return AppSettings() }
        let data = try Data(contentsOf: settingsURL)
        return try JSONDecoder().decode(AppSettings.self, from: data)
    }

    public func listProfiles() -> [SyncProfile] {
        lock.lock()
        defer { lock.unlock() }
        return cachedProfiles
    }

    public func profile(id: String) -> SyncProfile? {
        lock.lock()
        defer { lock.unlock() }
        return cachedProfiles.first(where: { $0.id == id })
    }

    public func getSettings() -> AppSettings {
        lock.lock()
        defer { lock.unlock() }
        return cachedSettings
    }

    public func saveSettings(_ settings: AppSettings) throws {
        lock.lock()
        defer { lock.unlock() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        try FileSafety.atomicWrite(data, to: settingsURL, permissions: 0o600)
        cachedSettings = settings
    }

    /// Validates that `candidate` does not nest inside or enclose another profile from a different account
    /// unless the parent profile explicitly excludes the child's relative path.
    public static func validateNestedPaths(candidate: SyncProfile, existing: [SyncProfile]) throws {
        let candPath = standardizePath(candidate.localPath)
        guard !candPath.isEmpty else { return }

        for other in existing where other.id != candidate.id {
            let otherPath = standardizePath(other.localPath)
            guard !otherPath.isEmpty else { continue }

            let sameAccount = (other.engine == candidate.engine &&
                               other.accountEmail.lowercased() == candidate.accountEmail.lowercased() &&
                               other.remoteName == candidate.remoteName)
            if sameAccount { continue }

            if candPath == otherPath {
                throw ConfigValidationError.nestedPathConflict(
                    candidatePath: candPath,
                    existingProfileName: other.name,
                    existingPath: otherPath
                )
            }

            if candPath.hasPrefix(otherPath + "/") {
                let rel = String(candPath.dropFirst(otherPath.count + 1))
                if !isRelativePathExcluded(rel, in: other.excludes) {
                    throw ConfigValidationError.nestedPathConflict(
                        candidatePath: candPath,
                        existingProfileName: other.name,
                        existingPath: otherPath
                    )
                }
            } else if otherPath.hasPrefix(candPath + "/") {
                let rel = String(otherPath.dropFirst(candPath.count + 1))
                if !isRelativePathExcluded(rel, in: candidate.excludes) {
                    throw ConfigValidationError.nestedPathConflict(
                        candidatePath: candPath,
                        existingProfileName: other.name,
                        existingPath: otherPath
                    )
                }
            }
        }
    }

    private static func isRelativePathExcluded(_ relPath: String, in excludes: [String]) -> Bool {
        let firstComponent = relPath.split(separator: "/").first.map(String.init) ?? relPath
        for pattern in excludes {
            let cleaned = pattern
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let base = cleaned.hasSuffix("/**") ? String(cleaned.dropLast(3)) : cleaned
            if base == relPath || base == firstComponent || relPath.hasPrefix(base + "/") {
                return true
            }
        }
        return false
    }

    public static func standardizePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded).standardizedFileURL
        var s = url.path
        while s.count > 1 && s.hasSuffix("/") {
            s.removeLast()
        }
        return s
    }

    public func upsertProfile(_ profile: SyncProfile) throws {
        lock.lock()
        defer { lock.unlock() }
        try ConfigStore.validateNestedPaths(candidate: profile, existing: cachedProfiles)
        if let idx = cachedProfiles.firstIndex(where: { $0.id == profile.id }) {
            cachedProfiles[idx] = profile
        } else {
            cachedProfiles.append(profile)
        }
        try persistProfilesLocked()
    }

    public func deleteProfile(id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        cachedProfiles.removeAll { $0.id == id }
        try persistProfilesLocked()
    }

    private func persistProfilesLocked() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(cachedProfiles)
        try FileSafety.atomicWrite(data, to: profilesURL, permissions: 0o600)
    }

    public func exportCrossMacTemplate(to destination: URL) throws {
        let profiles = listProfiles()
        let settings = getSettings()
        let template = CrossMacTemplate(sourceMachine: settings.machineId, profiles: profiles)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(template)
        try FileSafety.atomicWrite(data, to: destination, permissions: 0o644)
    }

    @discardableResult
    public func importCrossMacTemplate(from source: URL) throws -> [SyncProfile] {
        let data = try Data(contentsOf: source)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let template = try decoder.decode(CrossMacTemplate.self, from: data)
        let imported = template.profiles.map { $0.toLocalProfile(localPath: "") }
        for profile in imported {
            try upsertProfile(profile)
        }
        return imported
    }
}
