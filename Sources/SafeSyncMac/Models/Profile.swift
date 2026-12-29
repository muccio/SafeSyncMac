import Foundation

public enum SyncEngineType: String, Codable, CaseIterable, Identifiable, Sendable {
    case mega = "mega"
    case rcloneGDrive = "rclone_gdrive"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .mega: return "MEGA (MEGAcmd)"
        case .rcloneGDrive: return "Google Drive (rclone)"
        }
    }
}

public enum SyncMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case localToRemoteDev = "local_to_remote_dev"
    case localToRemoteCopy = "local_to_remote_copy"
    case bidirectionalActive = "bidirectional_active"
    case offloadArchive = "offload_archive"

    public var id: String { rawValue }

    public var italianLabel: String {
        switch self {
        case .localToRemoteDev: return "Locale → Remoto (Dev)"
        case .localToRemoteCopy: return "Locale → Remoto (Copia)"
        case .bidirectionalActive: return "Bidirezionale Attivo"
        case .offloadArchive: return "Archivio Offload (Solo Cloud)"
        }
    }
}

public enum ProfileStatus: String, Codable, Sendable {
    case idle = "IDLE"
    case syncing = "SYNCING"
    case paused = "PAUSED"
    case needsReview = "NEEDS_REVIEW"
    case authExpired = "AUTH_EXPIRED"
    case error = "ERROR"

    public var italianLabel: String {
        switch self {
        case .idle: return "Inattivo"
        case .syncing: return "Sincronizzazione…"
        case .paused: return "In pausa"
        case .needsReview: return "Richiede revisione"
        case .authExpired: return "Autenticazione scaduta"
        case .error: return "Errore"
        }
    }
}

public struct SyncProfile: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var engine: SyncEngineType
    public var accountEmail: String
    public var remoteName: String
    public var localPath: String
    public var remotePath: String
    public var mode: SyncMode
    public var excludes: [String]
    public var maxDelete: Int
    public var heavyThresholdMB: Int
    public var directUnlinkOnDehydrate: Bool
    public var enabled: Bool
    public var dryRun: Bool
    public var autoWatch: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case engine
        case accountEmail = "account_email"
        case remoteName = "remote_name"
        case localPath = "local_path"
        case remotePath = "remote_path"
        case mode
        case excludes
        case maxDelete = "max_delete"
        case heavyThresholdMB = "heavy_threshold_mb"
        case directUnlinkOnDehydrate = "direct_unlink_on_dehydrate"
        case enabled
        case dryRun = "dry_run"
        case autoWatch = "auto_watch"
    }

    public init(
        id: String = UUID().uuidString,
        name: String,
        engine: SyncEngineType,
        accountEmail: String,
        remoteName: String,
        localPath: String,
        remotePath: String,
        mode: SyncMode = .localToRemoteDev,
        excludes: [String] = SyncProfile.defaultExcludes,
        maxDelete: Int = 10,
        heavyThresholdMB: Int = 50,
        directUnlinkOnDehydrate: Bool = false,
        enabled: Bool = false,
        dryRun: Bool = true,
        autoWatch: Bool = true
    ) {
        self.id = id
        self.name = name
        self.engine = engine
        self.accountEmail = accountEmail
        self.remoteName = remoteName
        self.localPath = localPath
        self.remotePath = remotePath
        self.mode = mode
        self.excludes = excludes
        self.maxDelete = maxDelete
        self.heavyThresholdMB = heavyThresholdMB
        self.directUnlinkOnDehydrate = directUnlinkOnDehydrate
        self.enabled = enabled
        self.dryRun = dryRun
        self.autoWatch = autoWatch
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        engine = try c.decode(SyncEngineType.self, forKey: .engine)
        accountEmail = try c.decode(String.self, forKey: .accountEmail)
        remoteName = try c.decode(String.self, forKey: .remoteName)
        localPath = try c.decode(String.self, forKey: .localPath)
        remotePath = try c.decode(String.self, forKey: .remotePath)
        mode = try c.decode(SyncMode.self, forKey: .mode)
        excludes = try c.decodeIfPresent([String].self, forKey: .excludes) ?? SyncProfile.defaultExcludes
        maxDelete = try c.decodeIfPresent(Int.self, forKey: .maxDelete) ?? 10
        heavyThresholdMB = try c.decodeIfPresent(Int.self, forKey: .heavyThresholdMB) ?? 50
        directUnlinkOnDehydrate = try c.decodeIfPresent(Bool.self, forKey: .directUnlinkOnDehydrate) ?? false
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        dryRun = try c.decodeIfPresent(Bool.self, forKey: .dryRun) ?? true
        autoWatch = try c.decodeIfPresent(Bool.self, forKey: .autoWatch) ?? true
    }

    public static let defaultExcludes: [String] = [
        "venv/**",
        ".venv/**",
        "__pycache__/**",
        "node_modules/**",
        ".DS_Store",
        "~$*",
        "*.tmp"
    ]

    public var heavyThresholdBytes: Int64 {
        Int64(heavyThresholdMB) * 1024 * 1024
    }

    public var supportsCloudStubs: Bool {
        if engine == .mega && mode == .bidirectionalActive {
            return false
        }
        return true
    }
}

public struct CrossMacTemplateProfile: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var engine: SyncEngineType
    public var accountEmail: String
    public var remoteName: String
    public var remotePath: String
    public var mode: SyncMode
    public var excludes: [String]
    public var maxDelete: Int
    public var heavyThresholdMB: Int
    public var directUnlinkOnDehydrate: Bool

    enum CodingKeys: String, CodingKey {
        case id, name, engine
        case accountEmail = "account_email"
        case remoteName = "remote_name"
        case remotePath = "remote_path"
        case mode, excludes
        case maxDelete = "max_delete"
        case heavyThresholdMB = "heavy_threshold_mb"
        case directUnlinkOnDehydrate = "direct_unlink_on_dehydrate"
    }

    public init(from profile: SyncProfile) {
        self.id = profile.id
        self.name = profile.name
        self.engine = profile.engine
        self.accountEmail = profile.accountEmail
        self.remoteName = profile.remoteName
        self.remotePath = profile.remotePath
        self.mode = profile.mode
        self.excludes = profile.excludes
        self.maxDelete = profile.maxDelete
        self.heavyThresholdMB = profile.heavyThresholdMB
        self.directUnlinkOnDehydrate = profile.directUnlinkOnDehydrate
    }

    public func toLocalProfile(localPath: String = "") -> SyncProfile {
        SyncProfile(
            id: id,
            name: name,
            engine: engine,
            accountEmail: accountEmail,
            remoteName: remoteName,
            localPath: localPath,
            remotePath: remotePath,
            mode: mode,
            excludes: excludes,
            maxDelete: maxDelete,
            heavyThresholdMB: heavyThresholdMB,
            directUnlinkOnDehydrate: directUnlinkOnDehydrate,
            enabled: false,
            dryRun: true
        )
    }
}

public struct CrossMacTemplate: Codable, Equatable, Sendable {
    public var schema: String
    public var exportedAt: Date
    public var sourceMachine: String
    public var profiles: [CrossMacTemplateProfile]

    enum CodingKeys: String, CodingKey {
        case schema
        case exportedAt = "exported_at"
        case sourceMachine = "source_machine"
        case profiles
    }

    public init(sourceMachine: String, profiles: [SyncProfile]) {
        self.schema = "safesyncmac.template.v1"
        self.exportedAt = Date()
        self.sourceMachine = sourceMachine
        self.profiles = profiles.map { CrossMacTemplateProfile(from: $0) }
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var rclonePathOverride: String?
    public var megaBinDirOverride: String?
    public var machineId: String

    enum CodingKeys: String, CodingKey {
        case rclonePathOverride = "rclone_path_override"
        case megaBinDirOverride = "mega_bin_dir_override"
        case machineId = "machine_id"
    }

    public init(
        rclonePathOverride: String? = nil,
        megaBinDirOverride: String? = nil,
        machineId: String = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
    ) {
        self.rclonePathOverride = rclonePathOverride
        self.megaBinDirOverride = megaBinDirOverride
        self.machineId = machineId
    }
}
