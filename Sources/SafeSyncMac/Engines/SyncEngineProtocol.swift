import Foundation

public struct RemoteItemMeta: Equatable, Codable, Sendable {
    public let remotePath: String
    public let remoteID: String?
    public let sizeBytes: Int64
    public let md5: String?
    public let mtime: TimeInterval
    public let isDir: Bool

    public init(
        remotePath: String,
        remoteID: String? = nil,
        sizeBytes: Int64,
        md5: String? = nil,
        mtime: TimeInterval,
        isDir: Bool = false
    ) {
        self.remotePath = remotePath
        self.remoteID = remoteID
        self.sizeBytes = sizeBytes
        self.md5 = md5
        self.mtime = mtime
        self.isDir = isDir
    }
}

public struct SyncCycleReport: Equatable, Sendable {
    public var uploadedCount: Int = 0
    public var deletedCount: Int = 0
    public var backedUpCount: Int = 0
    public var quarantinedCount: Int = 0
    public var skippedIgnoredCount: Int = 0
    public var dryRun: Bool = false
    public var abortedReason: String? = nil
    public var needsReview: Bool = false
    public var authExpired: Bool = false

    public init(
        uploadedCount: Int = 0,
        deletedCount: Int = 0,
        backedUpCount: Int = 0,
        quarantinedCount: Int = 0,
        skippedIgnoredCount: Int = 0,
        dryRun: Bool = false,
        abortedReason: String? = nil,
        needsReview: Bool = false,
        authExpired: Bool = false
    ) {
        self.uploadedCount = uploadedCount
        self.deletedCount = deletedCount
        self.backedUpCount = backedUpCount
        self.quarantinedCount = quarantinedCount
        self.skippedIgnoredCount = skippedIgnoredCount
        self.dryRun = dryRun
        self.abortedReason = abortedReason
        self.needsReview = needsReview
        self.authExpired = authExpired
    }
}

public enum SyncEngineError: Error, LocalizedError, Equatable {
    case binaryNotFound(String)
    case excludeFileInvalid(String)
    case processFailed(command: String, exitCode: Int32, stderr: String)
    case authExpired(account: String, detail: String)
    case remoteNotFound(String)
    case unsupportedOperation(String)
    case networkFailure(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let b): return "Binary not found: \(b)"
        case .excludeFileInvalid(let m): return "Exclude file invalid: \(m)"
        case .processFailed(let cmd, let code, let err): return "Command '\(cmd)' failed (exit \(code)): \(err)"
        case .authExpired(let acc, let d): return "OAuth token expired for \(acc): \(d)"
        case .remoteNotFound(let p): return "Remote path not found: \(p)"
        case .unsupportedOperation(let m): return "Unsupported operation: \(m)"
        case .networkFailure(let m): return "Network failure: \(m)"
        }
    }
}

public protocol SyncEngineProtocol: AnyObject {
    var engineType: SyncEngineType { get }

    func statRemote(profile: SyncProfile, relPath: String) async throws -> RemoteItemMeta?
    func listRemote(profile: SyncProfile) async throws -> [RemoteItemMeta]

    func uploadFile(
        profile: SyncProfile,
        localFile: URL,
        relPath: String,
        backupDir: String?,
        dryRun: Bool,
        isHeavy: Bool
    ) async throws -> RemoteItemMeta

    func downloadFile(
        profile: SyncProfile,
        relPath: String,
        toLocalFile: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws

    func deleteRemote(profile: SyncProfile, relPath: String, dryRun: Bool) async throws

    func createShareLink(profile: SyncProfile, relPath: String, remoteID: String?) async throws -> URL
    func webURL(profile: SyncProfile, relPath: String, remoteID: String?) -> URL?
}

public enum SubprocessRunner {
    public struct Output: Sendable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String
    }

    public static func run(
        executablePath: String,
        arguments: [String],
        environment: [String: String]? = nil,
        qos: QualityOfService = .utility
    ) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: qos == .background ? .background : .utility).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executablePath)
                proc.arguments = arguments
                var mergedEnv = environment ?? ProcessInfo.processInfo.environment
                let exeDir = URL(fileURLWithPath: executablePath).deletingLastPathComponent().path
                let extraPaths = [
                    exeDir,
                    "/Applications/MEGAcmd.app/Contents/MacOS",
                    "/opt/homebrew/bin",
                    "/usr/local/bin",
                    "/usr/bin",
                    "/bin"
                ]
                let existingPath = mergedEnv["PATH"] ?? ""
                let existingParts = existingPath.split(separator: ":").map(String.init)
                var finalParts: [String] = []
                for p in extraPaths + existingParts {
                    if !p.isEmpty && !finalParts.contains(p) {
                        finalParts.append(p)
                    }
                }
                mergedEnv["PATH"] = finalParts.joined(separator: ":")
                proc.environment = mergedEnv
                proc.qualityOfService = qos

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                let out = Output(
                    exitCode: proc.terminationStatus,
                    stdout: String(data: stdoutData, encoding: .utf8) ?? "",
                    stderr: String(data: stderrData, encoding: .utf8) ?? ""
                )
                continuation.resume(returning: out)
            }
        }
    }
}
