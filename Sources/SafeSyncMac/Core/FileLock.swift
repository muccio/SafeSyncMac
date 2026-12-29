import Foundation
import Darwin
import CryptoKit

public enum FileSafetyError: Error, LocalizedError, Equatable {
    case lockBusy(profileId: String)
    case lockFailed(path: String, errno: Int32)
    case atomicWriteFailed(String)
    case sentinelMissing(path: String)
    case sentinelMismatch(expected: String, found: String)
    case localPathNotWritable(path: String)
    case cloneFailed(String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case checksumMismatch(expected: String, actual: String)

    public var errorDescription: String? {
        switch self {
        case .lockBusy(let id): return "Profile \(id) is already locked by another operation."
        case .lockFailed(let p, let e): return "Failed to lock \(p): errno \(e)"
        case .atomicWriteFailed(let m): return "Atomic write failed: \(m)"
        case .sentinelMissing(let p): return "Sentinel missing or unreadable at \(p)"
        case .sentinelMismatch(let e, let f): return "Sentinel mismatch: expected \(e), found \(f)"
        case .localPathNotWritable(let p): return "Local path does not exist or is not writable: \(p)"
        case .cloneFailed(let m): return "Staging clone failed: \(m)"
        case .sizeMismatch(let e, let a): return "Size mismatch: expected \(e) bytes, got \(a)"
        case .checksumMismatch(let e, let a): return "Checksum mismatch: expected \(e), got \(a)"
        }
    }
}

public final class ProfileLock {
    private let fd: Int32
    public let lockPath: String

    private init(fd: Int32, lockPath: String) {
        self.fd = fd
        self.lockPath = lockPath
    }

    public static func acquire(locksDirectory: URL, profileId: String) throws -> ProfileLock {
        try FileManager.default.createDirectory(at: locksDirectory, withIntermediateDirectories: true)
        let lockURL = locksDirectory.appendingPathComponent("\(profileId).lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o600)
        if fd < 0 {
            throw FileSafetyError.lockFailed(path: lockURL.path, errno: errno)
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                throw FileSafetyError.lockBusy(profileId: profileId)
            }
            throw FileSafetyError.lockFailed(path: lockURL.path, errno: err)
        }
        return ProfileLock(fd: fd, lockPath: lockURL.path)
    }

    public func release() {
        flock(fd, LOCK_UN)
        close(fd)
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}

public struct SentinelPayload: Codable, Equatable, Sendable {
    public let profileId: String
    public let machineId: String
    public let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case profileId = "profile_id"
        case machineId = "machine_id"
        case createdAt = "created_at"
    }
}

public enum FileSafety {
    public static let sentinelFileName = ".safesync_sentinel"
    public static let stagingDirName = ".cloudsync_tmp"

    /// Atomically writes `data` to `destination` using same-volume temp file -> fsync -> exact byte check -> rename.
    public static func atomicWrite(
        _ data: Data,
        to destination: URL,
        permissions: mode_t? = nil
    ) throws {
        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpName = ".\(destination.lastPathComponent).\(UUID().uuidString).tmp"
        let tmpURL = dir.appendingPathComponent(tmpName)

        let fd = open(tmpURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        if fd < 0 {
            throw FileSafetyError.atomicWriteFailed("open(\(tmpURL.path)) failed: errno \(errno)")
        }

        var closed = false
        defer {
            if !closed { close(fd) }
        }

        do {
            try data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var totalWritten = 0
                while totalWritten < data.count {
                    let n = write(fd, base.advanced(by: totalWritten), data.count - totalWritten)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw FileSafetyError.atomicWriteFailed("write failed: errno \(errno)")
                    }
                    totalWritten += n
                }
            }

            if fsync(fd) != 0 {
                throw FileSafetyError.atomicWriteFailed("fsync failed: errno \(errno)")
            }

            var st = stat()
            if fstat(fd, &st) != 0 || Int64(st.st_size) != Int64(data.count) {
                throw FileSafetyError.sizeMismatch(expected: Int64(data.count), actual: Int64(st.st_size))
            }

            if let perms = permissions {
                if fchmod(fd, perms) != 0 {
                    throw FileSafetyError.atomicWriteFailed("fchmod failed: errno \(errno)")
                }
            }

            close(fd)
            closed = true

            if rename(tmpURL.path, destination.path) != 0 {
                throw FileSafetyError.atomicWriteFailed("rename failed: errno \(errno)")
            }
        } catch {
            if !closed {
                close(fd)
                closed = true
            }
            unlink(tmpURL.path)
            throw error
        }
    }

    /// Checks whether a file is currently locked for writing by another process via non-blocking flock/fcntl.
    public static func isFileOpenForWriting(at url: URL) -> Bool {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK)
        if fd < 0 { return true }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK || errno == EAGAIN {
                return true
            }
        } else {
            flock(fd, LOCK_UN)
        }
        var fl = flock()
        fl.l_type = Int16(F_WRLCK)
        fl.l_whence = Int16(SEEK_SET)
        fl.l_start = 0
        fl.l_len = 0
        if fcntl(fd, F_GETLK, &fl) == 0 && fl.l_type != Int16(F_UNLCK) {
            return true
        }
        return false
    }

    /// Zero-byte APFS copy-on-write clone using Darwin `clonefile(src, dst, 0)`.
    /// Falls back to FileManager.copyItem ONLY on EXDEV or ENOTSUP.
    public static func cloneForStaging(from src: URL, to dst: URL) throws {
        let dir = dst.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        unlink(dst.path)

        let rc = src.path.withCString { cSrc in
            dst.path.withCString { cDst in
                clonefile(cSrc, cDst, 0)
            }
        }
        if rc == 0 {
            return
        }
        let err = errno
        if err == EXDEV || err == ENOTSUP || err == EOPNOTSUPP {
            try FileManager.default.copyItem(at: src, to: dst)
            return
        }
        throw FileSafetyError.cloneFailed("clonefile(\(src.path) -> \(dst.path)) failed with errno \(err)")
    }

    /// Writes `.safesync_sentinel` atomically inside profile's `localPath`.
    public static func writeSentinel(for profile: SyncProfile, machineId: String) throws {
        let rootURL = URL(fileURLWithPath: profile.localPath, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir),
              isDir.boolValue,
              FileManager.default.isWritableFile(atPath: rootURL.path) else {
            throw FileSafetyError.localPathNotWritable(path: profile.localPath)
        }
        let payload = SentinelPayload(profileId: profile.id, machineId: machineId, createdAt: Date())
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(payload)
        let sentinelURL = rootURL.appendingPathComponent(sentinelFileName)
        try atomicWrite(data, to: sentinelURL, permissions: 0o644)
    }

    /// Verifies `localPath` exists, is writable, and `.safesync_sentinel` matches `profile.id`.
    public static func verifySentinel(for profile: SyncProfile) throws {
        let rootURL = URL(fileURLWithPath: profile.localPath, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir),
              isDir.boolValue,
              FileManager.default.isWritableFile(atPath: rootURL.path) else {
            throw FileSafetyError.localPathNotWritable(path: profile.localPath)
        }
        let sentinelURL = rootURL.appendingPathComponent(sentinelFileName)
        guard FileManager.default.fileExists(atPath: sentinelURL.path),
              let data = try? Data(contentsOf: sentinelURL) else {
            throw FileSafetyError.sentinelMissing(path: sentinelURL.path)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let payload = try? decoder.decode(SentinelPayload.self, from: data) else {
            throw FileSafetyError.sentinelMissing(path: sentinelURL.path)
        }
        guard payload.profileId == profile.id else {
            throw FileSafetyError.sentinelMismatch(expected: profile.id, found: payload.profileId)
        }
    }

    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func md5Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func fileSizeAndMtime(of url: URL) throws -> (size: Int64, mtime: TimeInterval) {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return (size, mtime)
    }

    public static func fsyncFile(at url: URL) throws {
        let fd = open(url.path, O_RDONLY)
        if fd < 0 {
            throw FileSafetyError.atomicWriteFailed("open for fsync failed: errno \(errno)")
        }
        defer { close(fd) }
        if fsync(fd) != 0 {
            throw FileSafetyError.atomicWriteFailed("fsync failed: errno \(errno)")
        }
    }
}
