import XCTest
@testable import SafeSyncMac

final class SafeSyncMacTests: XCTestCase {
    private var testRoot: URL!

    override func setUpWithError() throws {
        testRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("SafeSyncMacTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root = testRoot {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeEnv(
        name: String,
        machineId: String = "macbook-test",
        store: MockRemoteStore = MockRemoteStore(),
        runningApps: [RunningAppInfo] = []
    ) throws -> (ConfigStore, StateDB, SyncOrchestrator, MockRemoteStore, URL) {
        let cfgDir = testRoot.appendingPathComponent("\(name)_cfg", isDirectory: true)
        let localDir = testRoot.appendingPathComponent("\(name)_local", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)

        let config = ConfigStore(baseDirectory: cfgDir)
        let db = try StateDB(databaseURL: config.stateDBURL)
        let importer = HostAppImporter(runningAppProvider: MockRunningAppProvider(apps: runningApps))
        let orch = SyncOrchestrator(
            configStore: config,
            stateDB: db,
            hostImporter: importer,
            machineId: machineId,
            engineFactory: { profile in MockSyncEngine(engineType: profile.engine, store: store) }
        )
        orch.debounceInterval = 0.05
        return (config, db, orch, store, localDir)
    }

    private func writeBytes(_ count: Int, to url: URL, fillByte: UInt8 = 0x5A) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        let chunk = Data(repeating: fillByte, count: 1024 * 1024)
        var remaining = count
        while remaining > 0 {
            let n = min(remaining, chunk.count)
            try fh.write(contentsOf: n == chunk.count ? chunk : chunk.prefix(n))
            remaining -= n
        }
    }

    // 1. Sandbox Fixture & Dev Filter + Dry-Run Test
    func test01_SandboxFixtureDevFilterAndDryRun() async throws {
        let (config, _, orch, store, localDir) = try makeEnv(name: "t01")
        let profile = SyncProfile(
            name: "DevSandbox",
            engine: .rcloneGDrive,
            accountEmail: "dev@example.com",
            remoteName: "gdrive_dev",
            localPath: localDir.path,
            remotePath: "DevSandbox",
            mode: .localToRemoteDev,
            enabled: false,
            dryRun: true
        )
        XCTAssertFalse(profile.enabled)
        XCTAssertTrue(profile.dryRun)
        try config.upsertProfile(profile)
        try orch.enableProfile(id: profile.id)

        // Create 5 text files
        for i in 1...5 {
            try Data("doc \(i)".utf8).write(to: localDir.appendingPathComponent("doc_\(i).txt"))
        }
        // Create 50-file fake venv/
        let venvDir = localDir.appendingPathComponent("venv/lib", isDirectory: true)
        try FileManager.default.createDirectory(at: venvDir, withIntermediateDirectories: true)
        for i in 1...50 {
            try Data("py \(i)".utf8).write(to: venvDir.appendingPathComponent("m_\(i).py"))
        }
        // .DS_Store
        try Data("ds".utf8).write(to: localDir.appendingPathComponent(".DS_Store"))
        // 80 MB heavy_test.bin
        try writeBytes(80 * 1024 * 1024, to: localDir.appendingPathComponent("heavy_test.bin"))
        // 12 deletable files
        for i in 1...12 {
            try Data("del \(i)".utf8).write(to: localDir.appendingPathComponent("del_\(i).txt"))
        }

        // Verify pre-queue filter drops ignored paths
        XCTAssertTrue(SyncOrchestrator.shouldIgnorePath("venv/lib/m_1.py"))
        XCTAssertTrue(SyncOrchestrator.shouldIgnorePath(".DS_Store"))
        XCTAssertTrue(SyncOrchestrator.shouldIgnorePath(".safesync_sentinel"))
        XCTAssertTrue(SyncOrchestrator.shouldIgnorePath("foo.cloudstub"))
        XCTAssertFalse(SyncOrchestrator.shouldIgnorePath("doc_1.txt"))

        let report = try await orch.runSyncCycle(for: profile.id)
        XCTAssertTrue(report.dryRun)
        XCTAssertEqual(store.uploadCalls, 0, "dry_run: true MUST execute 0 remote writes")
        XCTAssertEqual(store.deleteCalls, 0, "dry_run: true MUST execute 0 remote deletes")
        XCTAssertGreaterThanOrEqual(report.skippedIgnoredCount, 50)
    }

    // 2. Collision & Nested-Path Guard Test + Cross-Mac Template Round-Trip
    func test02_CollisionNestedPathAndTemplateRoundTrip() throws {
        let runningApps = [
            RunningAppInfo(bundleIdentifier: "mega.mac", localizedName: "MEGAsync"),
            RunningAppInfo(bundleIdentifier: "com.google.drivefs", localizedName: "Google Drive")
        ]
        let (config, _, orch, _, localDir) = try makeEnv(name: "t02", runningApps: runningApps)

        let megaProf = SyncProfile(
            name: "MegaOverlap",
            engine: .mega,
            accountEmail: "me@mega.nz",
            remoteName: "mega",
            localPath: localDir.path,
            remotePath: "/Docs",
            mode: .bidirectionalActive
        )
        try config.upsertProfile(megaProf)

        XCTAssertThrowsError(try orch.enableProfile(id: megaProf.id)) { err in
            XCTAssertTrue(err is CollisionError)
        }

        // Nested path across different accounts must be rejected unless excluded in parent
        let nestedDir = localDir.appendingPathComponent("sub_other_account", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let otherAccountProf = SyncProfile(
            name: "OtherAccountNested",
            engine: .rcloneGDrive,
            accountEmail: "other@example.com",
            remoteName: "gdrive_other",
            localPath: nestedDir.path,
            remotePath: "Other"
        )
        XCTAssertThrowsError(try config.upsertProfile(otherAccountProf)) { err in
            XCTAssertTrue(err is ConfigValidationError)
        }

        // Cross-Mac Template Export / Import round-trip
        let tplURL = testRoot.appendingPathComponent("template.json")
        try config.exportCrossMacTemplate(to: tplURL)

        let secondCfgDir = testRoot.appendingPathComponent("imac_i9_cfg", isDirectory: true)
        let secondConfig = ConfigStore(baseDirectory: secondCfgDir)
        let imported = try secondConfig.importCrossMacTemplate(from: tplURL)
        XCTAssertEqual(imported.count, 1)
        XCTAssertEqual(imported[0].id, megaProf.id)
        XCTAssertEqual(imported[0].localPath, "", "Cross-Mac template must strip machine-specific local_path")
        XCTAssertFalse(imported[0].enabled)
        XCTAssertTrue(imported[0].dryRun)
    }

    // 3. Sentinel Hard-Abort Test
    func test03_SentinelHardAbortPreventsMassDeletion() async throws {
        let (config, _, orch, store, localDir) = try makeEnv(name: "t03")
        var profile = SyncProfile(
            name: "SentinelTest",
            engine: .rcloneGDrive,
            accountEmail: "user@example.com",
            remoteName: "gdrive_s",
            localPath: localDir.path,
            remotePath: "Root",
            mode: .localToRemoteDev,
            dryRun: false
        )
        try config.upsertProfile(profile)
        try orch.enableProfile(id: profile.id)

        // Initial upload of a file
        try Data("important".utf8).write(to: localDir.appendingPathComponent("keep.txt"))
        _ = try await orch.runSyncCycle(for: profile.id)
        XCTAssertEqual(store.uploadCalls, 1)

        // Corrupt sentinel & remove local file to simulate unmounted volume
        let sentinelURL = localDir.appendingPathComponent(FileSafety.sentinelFileName)
        try Data("{\"profile_id\":\"WRONG_ID\",\"machine_id\":\"x\",\"created_at\":\"2026-01-01T00:00:00Z\"}".utf8)
            .write(to: sentinelURL)
        try FileManager.default.removeItem(at: localDir.appendingPathComponent("keep.txt"))

        let report = try await orch.runSyncCycle(for: profile.id)
        XCTAssertNotNil(report.abortedReason)
        XCTAssertEqual(store.deleteCalls, 0, "Sentinel mismatch MUST abort with 0 remote deletions")
        profile = try XCTUnwrap(config.profile(id: profile.id))
        XCTAssertFalse(profile.enabled, "Profile must be paused on sentinel failure")
    }

    // 4. --max-delete & Fail-Closed Exclude Test
    func test04_MaxDeleteAndFailClosedExcludeArgs() async throws {
        let (config, db, orch, store, localDir) = try makeEnv(name: "t04")
        let profile = SyncProfile(
            name: "MaxDelTest",
            engine: .rcloneGDrive,
            accountEmail: "user@example.com",
            remoteName: "gdrive_md",
            localPath: localDir.path,
            remotePath: "Root",
            mode: .localToRemoteDev,
            maxDelete: 10,
            dryRun: false
        )
        try config.upsertProfile(profile)
        try orch.enableProfile(id: profile.id)

        // Upload 12 files
        for i in 1...12 {
            try Data("file \(i)".utf8).write(to: localDir.appendingPathComponent("f_\(i).txt"))
        }
        let initialReport = try await orch.runSyncCycle(for: profile.id)
        XCTAssertEqual(initialReport.uploadedCount, 12)

        // Delete all 12 locally (> maxDelete 10)
        for i in 1...12 {
            try FileManager.default.removeItem(at: localDir.appendingPathComponent("f_\(i).txt"))
        }
        let abortReport = try await orch.runSyncCycle(for: profile.id)
        XCTAssertTrue(abortReport.needsReview)
        XCTAssertNotNil(abortReport.abortedReason)
        XCTAssertEqual(store.deleteCalls, 0, "Exceeding maxDelete MUST perform 0 remote deletions")
        XCTAssertEqual(orch.status(for: profile.id), .needsReview)

        // Verify fail-closed exclude file + rclone CLI flags
        try db.upsertStub(StubRecord(
            profileId: profile.id,
            relPath: "archived/video.mov",
            state: "DEHYDRATED",
            remoteId: "gd_123",
            sizeBytes: 999,
            checksum: "abc",
            originalMtime: 1000,
            dehydratedAt: 1001
        ))
        let excludeURL = try orch.generateExcludeFile(for: profile)
        let excludeText = try String(contentsOf: excludeURL, encoding: .utf8)
        XCTAssertTrue(excludeText.contains("*.cloudstub"))
        XCTAssertTrue(excludeText.contains(".safesync_sentinel"))
        XCTAssertTrue(excludeText.contains("/archived/video.mov"))

        let args = try RcloneDriveEngine.buildSyncArguments(
            profile: profile,
            excludeFileURL: excludeURL,
            backupDir: "_SafeSync_Backup/2026-12-29/macbook",
            dryRun: false
        )
        XCTAssertTrue(args.contains("--use-mmap"))
        XCTAssertTrue(args.contains("--buffer-size"))
        XCTAssertTrue(args.contains("4M"))
        XCTAssertTrue(args.contains("--exclude-from"))
        XCTAssertTrue(args.contains("--max-delete"))
        XCTAssertFalse(args.contains("--delete-excluded"), "NEVER pass --delete-excluded")

        // Empty / missing exclude file MUST fail-closed
        let emptyExclude = testRoot.appendingPathComponent("empty.exclude")
        try Data().write(to: emptyExclude)
        XCTAssertThrowsError(try RcloneDriveEngine.buildSyncArguments(
            profile: profile,
            excludeFileURL: emptyExclude,
            backupDir: nil,
            dryRun: false
        ))
    }

    // 5. Zero-Lock APFS clonefile() Staging Test (80 MB)
    func test05_ZeroLockAPFSClonefileStaging80MB() async throws {
        let (config, _, orch, store, localDir) = try makeEnv(name: "t05")
        let profile = SyncProfile(
            name: "HeavyLane",
            engine: .rcloneGDrive,
            accountEmail: "heavy@example.com",
            remoteName: "gdrive_heavy",
            localPath: localDir.path,
            remotePath: "Heavy",
            mode: .localToRemoteDev,
            heavyThresholdMB: 50,
            dryRun: false
        )
        try config.upsertProfile(profile)
        try orch.enableProfile(id: profile.id)

        let heavyURL = localDir.appendingPathComponent("heavy_test.bin")
        try writeBytes(80 * 1024 * 1024, to: heavyURL, fillByte: 0xAA)
        let originalMD5 = try FileSafety.md5Hex(of: heavyURL)

        store.uploadDelayNs = 300_000_000 // 300ms
        let uploadStartedExp = expectation(description: "Heavy upload started on staged clone")
        var stagedPathUsed: String?

        store.onUploadStarted = { rel, url in
            if rel == "heavy_test.bin" {
                stagedPathUsed = url.path
                uploadStartedExp.fulfill()
            }
        }

        let syncTask = Task {
            try await orch.runSyncCycle(for: profile.id)
        }

        await fulfillment(of: [uploadStartedExp], timeout: 10.0)

        // Concurrently overwrite the LIVE heavy_test.bin while upload runs on cloned snapshot
        try Data("live overwrite while uploading".utf8).write(to: heavyURL)

        let report = try await syncTask.value
        XCTAssertEqual(report.uploadedCount, 1)
        XCTAssertNotNil(stagedPathUsed)
        XCTAssertTrue(stagedPathUsed?.contains(FileSafety.stagingDirName) == true)

        // Uploaded bytes must match original 80 MB snapshot, not the live overwrite
        let remoteObj = try XCTUnwrap(store.get(remoteName: "gdrive_heavy", relPath: "heavy_test.bin"))
        XCTAssertEqual(remoteObj.meta.sizeBytes, 80 * 1024 * 1024)
        XCTAssertEqual(remoteObj.meta.md5, originalMD5)

        // .cloudsync_tmp/ must be empty afterward
        let stagingDir = localDir.appendingPathComponent(FileSafety.stagingDirName)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty, ".cloudsync_tmp/ must be empty after staging cleanup")
    }

    // 6. Simulated Network Drop & 3-Retry Quarantine Isolation Test
    func test06_NetworkDropAnd3RetryQuarantineIsolation() async throws {
        let store = MockRemoteStore()
        let (config, db, orch, _, localDirA) = try makeEnv(name: "t06_A", store: store)
        let localDirB = testRoot.appendingPathComponent("t06_B_local", isDirectory: true)
        try FileManager.default.createDirectory(at: localDirB, withIntermediateDirectories: true)

        let profA = SyncProfile(
            name: "ProfileA",
            engine: .rcloneGDrive,
            accountEmail: "a@example.com",
            remoteName: "gdrive_a",
            localPath: localDirA.path,
            remotePath: "A",
            dryRun: false
        )
        let profB = SyncProfile(
            name: "ProfileB",
            engine: .rcloneGDrive,
            accountEmail: "b@example.com",
            remoteName: "gdrive_b",
            localPath: localDirB.path,
            remotePath: "B",
            dryRun: false
        )
        try config.upsertProfile(profA)
        try config.upsertProfile(profB)
        try orch.enableProfile(id: profA.id)
        try orch.enableProfile(id: profB.id)

        try Data("fail me".utf8).write(to: localDirA.appendingPathComponent("drop.txt"))
        try Data("succeed me".utf8).write(to: localDirB.appendingPathComponent("ok.txt"))

        store.setFail(profileId: profA.id, fail: true)

        // Run Profile A 3 times concurrently with Profile B
        async let reportB = orch.runSyncCycle(for: profB.id)
        for _ in 1...3 {
            _ = try await orch.runSyncCycle(for: profA.id)
        }
        let resB = try await reportB
        XCTAssertEqual(resB.uploadedCount, 1, "Profile B must complete unblocked while Profile A fails")

        let quarantined = db.quarantinedItems(for: profA.id)
        XCTAssertEqual(quarantined.count, 1)
        XCTAssertEqual(quarantined[0].relPath, "drop.txt")
        XCTAssertEqual(quarantined[0].retries, 3)

        // Clear network failure and retry
        store.setFail(profileId: profA.id, fail: false)
        let retryReport = try await orch.retryQuarantined(profileId: profA.id, relPath: "drop.txt")
        XCTAssertEqual(retryReport.uploadedCount, 1)
        XCTAssertTrue(db.quarantinedItems(for: profA.id).isEmpty)
    }

    // 7. Startup Crash Recovery Test
    func test07_StartupCrashRecoveryPreservesRealFileAndQuarantinesDuplicateStub() throws {
        let (config, db, orch, _, localDir) = try makeEnv(name: "t07")
        let profile = SyncProfile(
            name: "Recovery",
            engine: .rcloneGDrive,
            accountEmail: "r@example.com",
            remoteName: "gdrive_r",
            localPath: localDir.path,
            remotePath: "R"
        )
        try config.upsertProfile(profile)

        let realFile = localDir.appendingPathComponent("test.bin")
        let dupStub = CloudStubManager.stubURL(for: realFile)
        try Data("precious data".utf8).write(to: realFile)
        try Data("{\"schema\":\"safesyncmac.cloudstub.v1\"}".utf8).write(to: dupStub)

        let stagingDir = localDir.appendingPathComponent(FileSafety.stagingDirName, isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try Data("orphan".utf8).write(to: stagingDir.appendingPathComponent("orphan.tmp"))

        let report = orch.runStartupRecovery(for: profile)
        XCTAssertEqual(report.purgedTempFiles, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: realFile.path), "Real file MUST NEVER be deleted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dupStub.path), "Duplicate stub must be moved to quarantine")
        XCTAssertEqual(report.quarantinedDuplicateStubs.count, 1)
        XCTAssertEqual(db.stubs(for: profile.id, state: "CONFLICT").count, 1)

        let remainingTmp = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        XCTAssertTrue(remainingTmp.isEmpty)
    }

    // 8. Dehydrate -> Trash Stub -> Hydrate SHA-256 Integrity Test (Drive MD5 + MEGA handle)
    func test08_DehydrateTrashStubHydrateSHA256Integrity() async throws {
        for engineType in [SyncEngineType.rcloneGDrive, SyncEngineType.mega] {
            let (config, db, orch, store, localDir) = try makeEnv(name: "t08_\(engineType.rawValue)")
            let profile = SyncProfile(
                name: "StubCycle_\(engineType.rawValue)",
                engine: engineType,
                accountEmail: "stub@example.com",
                remoteName: "remote_\(engineType.rawValue)",
                localPath: localDir.path,
                remotePath: "Archive",
                mode: .offloadArchive,
                directUnlinkOnDehydrate: true,
                dryRun: false
            )
            try config.upsertProfile(profile)
            try orch.enableProfile(id: profile.id)

            let origFile = localDir.appendingPathComponent("photo.bin")
            let content = Data((0..<4096).map { UInt8($0 % 251) })
            try content.write(to: origFile)
            let expectedMtime = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: expectedMtime], ofItemAtPath: origFile.path)
            let origSHA256 = try FileSafety.sha256Hex(of: origFile)

            // Dehydrate
            let stubURL = try await orch.stubManager.dehydrate(
                profile: profile,
                relPath: "photo.bin",
                engine: orch.engine(for: profile),
                stateDB: db,
                locksDirectory: config.locksDirectory
            )
            XCTAssertFalse(FileManager.default.fileExists(atPath: origFile.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: stubURL.path))

            // Verify JSON v1 + chmod 0444
            let payload = try CloudStubManager.readStub(at: stubURL)
            XCTAssertEqual(payload.schema, CloudStubPayload.currentSchema)
            XCTAssertEqual(payload.sizeBytes, Int64(content.count))
            let attrs = try FileManager.default.attributesOfItem(atPath: stubURL.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            XCTAssertEqual(perms & 0o777, 0o444)

            // Simulate trashing a copy of stub & running sync cycle -> remote MUST remain intact
            let backupStubData = try Data(contentsOf: stubURL)
            chmod(stubURL.path, 0o644)
            try FileManager.default.removeItem(at: stubURL)
            _ = try await orch.runSyncCycle(for: profile.id)
            XCTAssertNotNil(store.get(remoteName: profile.remoteName, relPath: "photo.bin"), "Trashing .cloudstub MUST NEVER delete remote")
            XCTAssertEqual(store.deleteCalls, 0)

            // Restore stub and Hydrate
            try FileSafety.atomicWrite(backupStubData, to: stubURL, permissions: 0o444)
            let hydratedURL = try await orch.stubManager.hydrate(
                stubURL: stubURL,
                profile: profile,
                engine: orch.engine(for: profile),
                stateDB: db,
                locksDirectory: config.locksDirectory
            )
            XCTAssertEqual(hydratedURL.path, origFile.path)
            XCTAssertFalse(FileManager.default.fileExists(atPath: stubURL.path))
            XCTAssertEqual(try FileSafety.sha256Hex(of: hydratedURL), origSHA256)
            let (_, restoredMtime) = try FileSafety.fileSizeAndMtime(of: hydratedURL)
            XCTAssertEqual(restoredMtime, expectedMtime.timeIntervalSince1970, accuracy: 1.0)
        }
    }

    // 9. MEGA Bidirectional Block & Multi-Account Finder Routing Test
    func test09_MegaBidirectionalBlockAndMultiAccountFinderRouting() async throws {
        let store = MockRemoteStore()
        let (config, db, orch, _, localDirMega) = try makeEnv(name: "t09_mega", store: store)
        let dirWork = testRoot.appendingPathComponent("t09_work", isDirectory: true)
        let dirPersonal = testRoot.appendingPathComponent("t09_personal", isDirectory: true)
        try FileManager.default.createDirectory(at: dirWork, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirPersonal, withIntermediateDirectories: true)

        let megaBidi = SyncProfile(
            name: "MegaBidi",
            engine: .mega,
            accountEmail: "me@mega.nz",
            remoteName: "mega",
            localPath: localDirMega.path,
            remotePath: "/Bidi",
            mode: .bidirectionalActive,
            dryRun: false
        )
        let driveWork = SyncProfile(
            name: "DriveWork",
            engine: .rcloneGDrive,
            accountEmail: "work@company.com",
            remoteName: "gdrive_work",
            localPath: dirWork.path,
            remotePath: "Work",
            mode: .offloadArchive,
            directUnlinkOnDehydrate: true,
            dryRun: false
        )
        let drivePersonal = SyncProfile(
            name: "DrivePersonal",
            engine: .rcloneGDrive,
            accountEmail: "personal@gmail.com",
            remoteName: "gdrive_personal",
            localPath: dirPersonal.path,
            remotePath: "Personal",
            mode: .offloadArchive,
            directUnlinkOnDehydrate: true,
            dryRun: false
        )
        try config.upsertProfile(megaBidi)
        try config.upsertProfile(driveWork)
        try config.upsertProfile(drivePersonal)

        // MEGA bidirectional_active MUST block .cloudstub
        let megaFile = localDirMega.appendingPathComponent("secret.txt")
        try Data("hello".utf8).write(to: megaFile)
        do {
            _ = try await orch.stubManager.dehydrate(
                profile: megaBidi,
                relPath: "secret.txt",
                engine: orch.engine(for: megaBidi),
                stateDB: db,
                locksDirectory: config.locksDirectory
            )
            XCTFail("Expected MEGA bidirectional_active to block .cloudstub")
        } catch let err as CloudStubError {
            XCTAssertEqual(err, .blockedInBidirectionalMode)
        }

        // Dehydrate a file on DriveWork and test FinderServices directly on .cloudstub with 0 downloads
        let workFile = dirWork.appendingPathComponent("report.pdf")
        try Data("pdf bytes".utf8).write(to: workFile)
        let finder = FinderServicesHandler(orchestrator: orch)
        let stubURL = try await finder.dehydrate(fileURL: workFile)

        let downloadsBefore = store.downloadCalls
        let link = try await finder.copyCloudLink(for: stubURL)
        XCTAssertTrue(link.absoluteString.contains("drive.google.com"))
        XCTAssertEqual(store.downloadCalls, downloadsBefore, "Copia link Cloud from .cloudstub MUST perform 0 downloads")

        // Apri sul Web routes ?authuser=<email> correctly across 2 Drive accounts
        let workWeb = try await finder.webURL(for: stubURL)
        XCTAssertTrue(workWeb.absoluteString.contains("authuser=work@company.com"))

        let personalFile = dirPersonal.appendingPathComponent("notes.txt")
        try Data("personal".utf8).write(to: personalFile)
        let personalWeb = try await finder.webURL(for: personalFile)
        XCTAssertTrue(personalWeb.absoluteString.contains("authuser=personal@gmail.com"))
    }

    // 10. Simulated Dual-Mac Conflict Test (MacBook vs iMac-i9)
    func test10_DualMacConflictPreservesBackupWithoutDataLoss() async throws {
        let sharedRemote = MockRemoteStore()
        let (cfgMB, _, orchMB, _, dirMB) = try makeEnv(name: "t10_mb", machineId: "macbook", store: sharedRemote)
        let (cfgIM, _, orchIM, _, dirIM) = try makeEnv(name: "t10_im", machineId: "imac-i9", store: sharedRemote)

        let profMB = SyncProfile(
            id: "shared-prof",
            name: "Shared",
            engine: .rcloneGDrive,
            accountEmail: "dual@example.com",
            remoteName: "gdrive_shared",
            localPath: dirMB.path,
            remotePath: "Shared",
            dryRun: false
        )
        let profIM = SyncProfile(
            id: "shared-prof",
            name: "Shared",
            engine: .rcloneGDrive,
            accountEmail: "dual@example.com",
            remoteName: "gdrive_shared",
            localPath: dirIM.path,
            remotePath: "Shared",
            dryRun: false
        )
        try cfgMB.upsertProfile(profMB)
        try cfgIM.upsertProfile(profIM)
        try orchMB.enableProfile(id: profMB.id)
        try orchIM.enableProfile(id: profIM.id)

        // Both Macs start at v1
        try Data("version 1".utf8).write(to: dirMB.appendingPathComponent("shared.txt"))
        try Data("version 1".utf8).write(to: dirIM.appendingPathComponent("shared.txt"))
        _ = try await orchMB.runSyncCycle(for: profMB.id)
        _ = try await orchIM.runSyncCycle(for: profIM.id)

        // MacBook edits and syncs v2 while iMac-i9 is offline
        try Data("version 2 from macbook".utf8).write(to: dirMB.appendingPathComponent("shared.txt"))
        _ = try await orchMB.runSyncCycle(for: profMB.id)

        // iMac-i9 edits offline to v2-imac and reconnects
        try Data("version 2 from imac-i9".utf8).write(to: dirIM.appendingPathComponent("shared.txt"))
        let imacReport = try await orchIM.runSyncCycle(for: profIM.id)

        XCTAssertEqual(imacReport.backedUpCount, 1, "Divergent remote must be backed up before upload")
        XCTAssertEqual(sharedRemote.backupCount(), 1)
        let backupEntry = try XCTUnwrap(sharedRemote.allBackups().first)
        XCTAssertTrue(backupEntry.key.contains("_SafeSync_Backup/"))
        XCTAssertTrue(backupEntry.key.contains("imac-i9"))
        XCTAssertEqual(String(data: backupEntry.value.data, encoding: .utf8), "version 2 from macbook")
        let latestRemote = try XCTUnwrap(sharedRemote.get(remoteName: "gdrive_shared", relPath: "shared.txt"))
        XCTAssertEqual(String(data: latestRemote.data, encoding: .utf8), "version 2 from imac-i9")
    }

    // 11. SQLite Bounds Test (WAL, synchronous=FULL, cache_size=-2000, audit_log cap 1,000)
    func test11_SQLitePragmasAndAuditLogCap() throws {
        let dbURL = testRoot.appendingPathComponent("bounds.sqlite")
        let db = try StateDB(databaseURL: dbURL)

        XCTAssertEqual(db.queryPragma("journal_mode")?.lowercased(), "wal")
        XCTAssertEqual(db.queryPragma("synchronous"), "2") // FULL = 2
        XCTAssertEqual(db.queryPragma("cache_size"), "-2000")
        XCTAssertEqual(db.queryPragma("auto_vacuum"), "2") // INCREMENTAL = 2

        for i in 1...1050 {
            db.appendAuditLog(profileId: "p1", level: "INFO", action: "TEST", message: "entry \(i)")
        }
        XCTAssertEqual(db.auditLogCount(), 1000, "audit_log must auto-prune to 1,000 rows")
    }

    // 12. Real rclone Local-Filesystem Integration Test (runs automatically whenever rclone is bundled or installed)
    func test12_RealRcloneLocalBackendIntegration() async throws {
        let locator = BinaryLocator()
        guard let rclonePath = locator.locateRclone() else {
            throw XCTSkip("rclone not available in environment; skipping live rclone local-backend test")
        }

        let cfgDir = testRoot.appendingPathComponent("t12_cfg", isDirectory: true)
        let localDir = testRoot.appendingPathComponent("t12_local", isDirectory: true)
        let remoteDir = testRoot.appendingPathComponent("t12_remote", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remoteDir, withIntermediateDirectories: true)

        let config = ConfigStore(baseDirectory: cfgDir)
        let db = try StateDB(databaseURL: config.stateDBURL)
        let engine = RcloneDriveEngine(binaryLocator: BinaryLocator(rcloneOverride: rclonePath))
        let orch = SyncOrchestrator(
            configStore: config,
            stateDB: db,
            hostImporter: HostAppImporter(runningAppProvider: MockRunningAppProvider(apps: [])),
            machineId: "real-rclone-test",
            engineFactory: { _ in engine }
        )

        let profile = SyncProfile(
            name: "RealRcloneLocal",
            engine: .rcloneGDrive,
            accountEmail: "localtest@example.com",
            remoteName: "local",
            localPath: localDir.path,
            remotePath: remoteDir.path,
            mode: .offloadArchive,
            directUnlinkOnDehydrate: true,
            dryRun: false
        )
        try config.upsertProfile(profile)
        try orch.enableProfile(id: profile.id)

        // Create real file + ignored venv/
        let docURL = localDir.appendingPathComponent("real_doc.txt")
        let payloadData = Data("SafeSyncMac real rclone E2E payload 1234567890".utf8)
        try payloadData.write(to: docURL)
        let origSHA = try FileSafety.sha256Hex(of: docURL)

        let venvDir = localDir.appendingPathComponent("venv/pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: venvDir, withIntermediateDirectories: true)
        try Data("ignored".utf8).write(to: venvDir.appendingPathComponent("skip.py"))

        // Run real rclone sync cycle
        let report = try await orch.runSyncCycle(for: profile.id)
        XCTAssertEqual(report.uploadedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: remoteDir.appendingPathComponent("real_doc.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteDir.appendingPathComponent("venv/pkg/skip.py").path))

        // Real rclone Dehydrate -> verify .cloudstub -> Hydrate -> SHA-256 match
        let stubURL = try await orch.stubManager.dehydrate(
            profile: profile,
            relPath: "real_doc.txt",
            engine: engine,
            stateDB: db,
            locksDirectory: config.locksDirectory
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: docURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stubURL.path))

        let hydratedURL = try await orch.stubManager.hydrate(
            stubURL: stubURL,
            profile: profile,
            engine: engine,
            stateDB: db,
            locksDirectory: config.locksDirectory
        )
        XCTAssertEqual(try FileSafety.sha256Hex(of: hydratedURL), origSHA)
    }
}
