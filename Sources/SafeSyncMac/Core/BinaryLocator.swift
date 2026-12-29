import Foundation

public struct BinaryLocator: Sendable {
    public let rcloneOverride: String?
    public let megaBinDirOverride: String?

    public init(rcloneOverride: String? = nil, megaBinDirOverride: String? = nil) {
        self.rcloneOverride = rcloneOverride
        self.megaBinDirOverride = megaBinDirOverride
    }

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private var preferredBrewBinDirs: [String] {
        #if arch(arm64)
        return ["/opt/homebrew/bin", "/usr/local/bin"]
        #else
        return ["/usr/local/bin", "/opt/homebrew/bin"]
        #endif
    }

    public func locateRclone() -> String? {
        if let override = rcloneOverride, !override.isEmpty,
           FileManager.default.isExecutableFile(atPath: override) {
            return override
        }
        if let envBin = ProcessInfo.processInfo.environment["SAFESYNC_RCLONE_BIN"],
           !envBin.isEmpty,
           FileManager.default.isExecutableFile(atPath: envBin) {
            return envBin
        }
        var candidates: [String] = []
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("bin/rclone").path)
        }
        candidates.append(contentsOf: preferredBrewBinDirs.map { "\($0)/rclone" })
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/rclone")
            }
        }
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    public func locateMegaTool(_ name: String) -> String? {
        var candidates: [String] = []
        if let overrideDir = megaBinDirOverride, !overrideDir.isEmpty {
            candidates.append("\(overrideDir)/\(name)")
        }
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("bin/\(name)").path)
        }
        candidates.append("/Applications/MEGAcmd.app/Contents/MacOS/\(name)")
        candidates.append(contentsOf: preferredBrewBinDirs.map { "\($0)/\(name)" })
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append("\(dir)/\(name)")
            }
        }
        for path in candidates {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    public func diagnosticsSummary() -> [String: String] {
        [
            "arch": BinaryLocator.currentArchitecture,
            "rclone": locateRclone() ?? "non trovato",
            "mega-ls": locateMegaTool("mega-ls") ?? "non trovato",
            "mega-sync": locateMegaTool("mega-sync") ?? "non trovato"
        ]
    }
}
