import XCTest
@testable import DisklesslyCore
@testable import DisklesslyEngine

final class UnpackTests: XCTestCase {
    func testUnpackReplacesStubWithVerifiedApp() throws {
        let world = try RestoreWorld()
        defer { world.cleanup() }
        try markStub(world)
        try world.engine.register(world.manifest, backend: try world.engine.repo, now: Date(timeIntervalSince1970: 1_700_000_000))
        let image = URL(fileURLWithPath: world.engine.config.repoPath).appendingPathComponent(world.manifest.image.file)
        let before = try Data(contentsOf: image)
        try world.engine.unpack(world.manifest)
        XCTAssertEqual(world.bundleID(at: world.dest), world.bundleID)
        XCTAssertEqual(try BundleHasher.treeHash(of: world.dest), world.manifest.app.treeHash)
        let journalDir = URL(fileURLWithPath: world.engine.config.stateDir).appendingPathComponent("unpack-journals")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: journalDir.path)) ?? []
        XCTAssertEqual(names, [])
        let state = StateStore(world.engine.config.stateDir).load()
        XCTAssertEqual(state.apps[world.bundleID]?.state, "unpacked")
        let record = try world.engine.ownDeviceRecord()
        XCTAssertFalse(record?.images.contains { $0.bundleId == world.bundleID } ?? false)
        XCTAssertEqual(try Data(contentsOf: image), before)
    }

    func testUnpackRefusesWhenTreeHashMismatch() throws {
        let world = try RestoreWorld()
        defer { world.cleanup() }
        try markStub(world)
        world.trace.corruptExtraction = true
        XCTAssertThrowsError(try world.engine.unpack(world.manifest)) { error in
            XCTAssertEqual((error as? DisklesslyError)?.exitCode, 5)
        }
        XCTAssertEqual(world.bundleID(at: world.dest), world.stubBundleID)
        let parent = world.dest.deletingLastPathComponent()
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
        XCTAssertFalse(leftovers.contains { $0.hasPrefix(".disklessly-unpack-") })
    }

    func testUnpackFaultAtEveryPhaseRecovers() throws {
        let phases = ["prepared", "extracted", "stubParked", "installed", "stubDeleted", "closed"]
        let edges = ["afterJournal", "afterMutation"]
        for phase in phases {
            for edge in edges {
                let world = try RestoreWorld()
                defer { world.cleanup() }
                try markStub(world)
                world.engine.faults.mode = .raised
                world.engine.faults.points = ["unpack.\(phase):\(edge)"]
                XCTAssertThrowsError(try world.engine.unpack(world.manifest), "\(phase) \(edge)") { error in
                    XCTAssertTrue(error is InjectedFault, "\(phase) \(edge) \(error)")
                }
                world.engine.faults.mode = .off
                world.engine.faults.points = []
                _ = try world.engine.recoverUnpackJournals()
                let id = world.bundleID(at: world.dest)
                XCTAssertTrue(id == world.bundleID || id == world.stubBundleID, "\(phase) \(edge) left \(id ?? "nothing")")
                if id == world.bundleID {
                    XCTAssertEqual(try BundleHasher.treeHash(of: world.dest), world.manifest.app.treeHash, "\(phase) \(edge)")
                }
                let before = id
                let second = try world.engine.recoverUnpackJournals()
                XCTAssertEqual(world.bundleID(at: world.dest), before, "\(phase) \(edge)")
                XCTAssertTrue(second.isEmpty || second.allSatisfy { $0.hasPrefix("noop ") }, "\(phase) \(edge) \(second)")
            }
        }
    }

    func testUnpackRefusesWhileRestoreActive() throws {
        let world = try RestoreWorld()
        defer { world.cleanup() }
        world.engine.faults.mode = .raised
        world.engine.faults.points = ["active:afterJournal"]
        XCTAssertThrowsError(try world.launch(wait: true))
        world.engine.faults.mode = .off
        world.engine.faults.points = []
        let before = world.bundleID(at: world.dest)
        XCTAssertThrowsError(try world.engine.unpack(world.manifest)) { error in
            XCTAssertEqual((error as? DisklesslyError)?.exitCode, 9)
        }
        XCTAssertEqual(world.bundleID(at: world.dest), before)
    }

    func testUnpackToDirLeavesStub() throws {
        let world = try RestoreWorld()
        defer { world.cleanup() }
        try markStub(world)
        try world.engine.register(world.manifest, backend: try world.engine.repo, now: Date(timeIntervalSince1970: 1_700_000_000))
        let before = try world.engine.ownDeviceRecord()
        let directory = world.root.appendingPathComponent("exported")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try world.engine.unpack(world.manifest, to: directory.path)
        let copied = directory.appendingPathComponent("Foo.app")
        XCTAssertEqual(world.bundleID(at: world.dest), world.stubBundleID)
        XCTAssertEqual(world.bundleID(at: copied), world.bundleID)
        XCTAssertEqual(try BundleHasher.treeHash(of: copied), world.manifest.app.treeHash)
        let after = try world.engine.ownDeviceRecord()
        XCTAssertEqual(after?.images.map(\.imageId), before?.images.map(\.imageId))
        XCTAssertThrowsError(try world.engine.unpack(world.manifest, to: directory.path)) { error in
            XCTAssertEqual((error as? DisklesslyError)?.exitCode, 2)
        }
        XCTAssertEqual(world.bundleID(at: world.dest), world.stubBundleID)
    }

    func testUnpackToDirHoldsTheAppLockWhilePrefetching() throws {
        let world = try RestoreWorld()
        defer { world.cleanup() }
        try markStub(world)
        try world.engine.register(world.manifest, backend: try world.engine.repo, now: Date(timeIntervalSince1970: 1_700_000_000))
        let directory = world.root.appendingPathComponent("exported")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cacheImage = URL(fileURLWithPath: world.engine.config.cacheDir)
            .appendingPathComponent("images/\(world.manifest.imageId).dmg")
        let lockURL = URL(fileURLWithPath: world.engine.config.stateDir)
            .appendingPathComponent("locks/app/\(world.manifest.bundleId).lock")
        try FileManager.default.createDirectory(at: lockURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var sawPrefetch = false
        var lockWasHeld = false
        world.engine.hasherOverride = { url in
            if url.path == cacheImage.path {
                sawPrefetch = true
                var probe = FileLock(path: lockURL.path)
                if (try? probe.tryLock()) == true {
                    probe.unlock()
                } else {
                    lockWasHeld = true
                }
            }
            return try SHA256Digest.hexFile(url)
        }

        try world.engine.unpack(world.manifest, to: directory.path)
        XCTAssertTrue(sawPrefetch, "the export path did not hash the prefetched image")
        XCTAssertTrue(lockWasHeld, "unpack --to bypassed the app lock during prefetch")
        XCTAssertEqual(world.bundleID(at: directory.appendingPathComponent("Foo.app")), world.bundleID)
    }

    func testUnpackToDirKeepsAnUnregisteredCacheImageThroughAttach() throws {
        let world = try RestoreWorld()
        defer { world.cleanup() }
        try markStub(world)
        let config = world.engine.config
        let imageID = world.manifest.imageId
        let paths = CachePaths(cacheDir: config.cacheDir, mountRoot: config.mountRoot)
        let cache = paths.image(imageID)
        let cacheBytes = try XCTUnwrap(cache.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize)
        XCTAssertGreaterThan(cacheBytes, 0)
        world.engine.config.quotaBytes = UInt64(cacheBytes)
        try Data(repeating: 0x58, count: 64 * 1024).write(to: paths.image("pinned-image"))
        let state = StateStore(config.stateDir)
        try state.update { local in
            local.apps["com.example.pinned"] = AppState(imageId: "pinned-image", pinned: true)
        }
        XCTAssertNil(state.load().apps[world.bundleID])
        let restore = world.engine.restore
        let attach = restore.services.attach
        restore.services.attach = { image, mount in
            XCTAssertTrue(FileManager.default.fileExists(atPath: image.path))
            XCTAssertNil(MountLease.tryAcquire(stateDir: config.stateDir, name: imageID))
            return try attach(image, mount)
        }
        let directory = world.root.appendingPathComponent("exported")
        try world.engine.unpack(world.manifest, to: directory.path)
        XCTAssertEqual(world.bundleID(at: directory.appendingPathComponent("Foo.app")), world.bundleID)
        XCTAssertEqual(world.bundleID(at: world.dest), world.stubBundleID)
    }

    func testUnpackRecoveryTable() {
        XCTAssertEqual(UnpackRecovery.decide(phase: "prepared", destIsStub: true, destIsApp: false, appNewVerified: false, parkedStubExists: false), .rollback)
        XCTAssertEqual(UnpackRecovery.decide(phase: "extracted", destIsStub: true, destIsApp: false, appNewVerified: true, parkedStubExists: false), .rollback)
        XCTAssertEqual(UnpackRecovery.decide(phase: "stubParked", destIsStub: false, destIsApp: false, appNewVerified: true, parkedStubExists: true), .installAndFinish)
        XCTAssertEqual(UnpackRecovery.decide(phase: "stubParked", destIsStub: false, destIsApp: false, appNewVerified: false, parkedStubExists: true), .restoreStub)
        XCTAssertEqual(UnpackRecovery.decide(phase: "stubParked", destIsStub: true, destIsApp: false, appNewVerified: true, parkedStubExists: false), .rollback)
        XCTAssertEqual(UnpackRecovery.decide(phase: "installed", destIsStub: false, destIsApp: true, appNewVerified: false, parkedStubExists: true), .deleteParkedStub)
        XCTAssertEqual(UnpackRecovery.decide(phase: "stubDeleted", destIsStub: false, destIsApp: true, appNewVerified: false, parkedStubExists: false), .deleteParkedStub)
        XCTAssertEqual(UnpackRecovery.decide(phase: "closed", destIsStub: false, destIsApp: true, appNewVerified: false, parkedStubExists: false), .deleteParkedStub)
        XCTAssertEqual(UnpackRecovery.decide(phase: "prepared", destIsStub: false, destIsApp: false, appNewVerified: false, parkedStubExists: false), .needsAttention)
        XCTAssertEqual(UnpackRecovery.decide(phase: "installed", destIsStub: false, destIsApp: false, appNewVerified: false, parkedStubExists: false), .needsAttention)
        XCTAssertEqual(UnpackRecovery.decide(phase: "closed", destIsStub: true, destIsApp: false, appNewVerified: false, parkedStubExists: false), .needsAttention)
        XCTAssertEqual(UnpackRecovery.decide(phase: "closed", destIsStub: false, destIsApp: false, appNewVerified: false, parkedStubExists: false), .needsAttention)
        XCTAssertEqual(UnpackRecovery.decide(phase: "closed", destIsStub: true, destIsApp: true, appNewVerified: false, parkedStubExists: false), .needsAttention)
        XCTAssertThrowsError(try UnpackArguments.parse(["App", "--delete-remote"])) { error in
            XCTAssertEqual((error as? DisklesslyError)?.exitCode, 2)
        }
    }

    private func markStub(_ world: RestoreWorld) throws {
        let resources = world.dest.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let object: [String: Any] = ["schema": "stub/1", "appId": world.bundleID, "imageId": world.manifest.imageId]
        try JSONSerialization.data(withJSONObject: object).write(to: resources.appendingPathComponent("stub.json"))
    }
}
