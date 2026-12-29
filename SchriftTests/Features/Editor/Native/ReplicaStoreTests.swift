import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class ReplicaStoreTests: XCTestCase {
    private enum Interrupted: Error { case crash }
    private var directory: URL!
    private var ownershipSuite: String!
    private var ownershipDefaults: UserDefaults!
    private let scope = ReplicaScope(
        serverOrigin: "https://docs.example", ownerUserID: UUID(), org: "docs", documentID: UUID())
    private let baseline = Data([0, 0])

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        ownershipSuite = "ReplicaStoreTests.\(UUID().uuidString)"
        ownershipDefaults = UserDefaults(suiteName: ownershipSuite)
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        ownershipDefaults?.removePersistentDomain(forName: ownershipSuite)
        ownershipDefaults = nil
        ownershipSuite = nil
    }

    private func store(
        interrupt: (@Sendable (ReplicaStore.Operation, ReplicaStore.Boundary) throws -> Void)? = nil
    ) -> ReplicaStore {
        ReplicaStore(directory: directory, interrupt: interrupt)
    }

    private func ownedStore(
        interrupt: (@Sendable (ReplicaStore.Operation, ReplicaStore.Boundary) throws -> Void)? = nil
    ) -> (ReplicaStore, ReplicaOwnershipStore) {
        let ownership = ReplicaOwnershipStore(userDefaults: ownershipDefaults)
        return (ReplicaStore(directory: directory, ownershipStore: ownership, interrupt: interrupt), ownership)
    }

    func testCreateAppendAndRelaunchRetainsScopeAndOrderedLocalAndRemoteUpdates() throws {
        let first = store()
        XCTAssertNil(try first.restore(for: scope))
        let created = try first.create(for: scope, checkpoint: baseline)
        XCTAssertEqual(created.revision, 0)
        let local = try first.append(
            Data([1, 2]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
        _ = try first.append(Data([3, 4]), for: scope, commandID: UUID(), baseRevision: 1, origin: .remote)

        let restored = try XCTUnwrap(store().restore(for: scope))
        XCTAssertEqual(restored.checkpoint, baseline)
        XCTAssertEqual(restored.updates, [Data([1, 2]), Data([3, 4])])
        XCTAssertEqual(restored.manifest.revision, 2)
        XCTAssertEqual(restored.manifest.outbox, [1])
        XCTAssertEqual(restored.manifest.generation, local.generation)
        XCTAssertThrowsError(try first.create(for: scope, checkpoint: Data([9])))
    }

    func testDuplicateCommandIsIdempotentButDifferentBytesAndStaleRevisionAreRefused() throws {
        let store = store()
        _ = try store.create(for: scope, checkpoint: baseline)
        let command = UUID()
        let committed = try store.append(Data([1]), for: scope, commandID: command, baseRevision: 0, origin: .local)
        XCTAssertEqual(
            try store.append(Data([1]), for: scope, commandID: command, baseRevision: 0, origin: .local), committed)
        XCTAssertThrowsError(
            try store.append(Data([2]), for: scope, commandID: command, baseRevision: 0, origin: .local))
        XCTAssertThrowsError(
            try store.append(Data([1]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local))
        XCTAssertEqual(try store.restore(for: scope)?.manifest.revision, 1)
    }

    func testAcknowledgmentCoversOnlyCapturedBatchAndIsIdempotent() throws {
        let store = store()
        _ = try store.create(for: scope, checkpoint: baseline)
        _ = try store.append(Data([1]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
        let batch = try XCTUnwrap(store.outbox(for: scope))
        _ = try store.append(Data([2]), for: scope, commandID: UUID(), baseRevision: 1, origin: .local)
        try store.acknowledge(batch)
        try store.acknowledge(batch)
        let restored = try XCTUnwrap(store.restore(for: scope))
        XCTAssertEqual(restored.manifest.outbox, [2])
        XCTAssertEqual(restored.manifest.httpAcknowledgedThrough, 1)
        XCTAssertEqual(try store.outbox(for: scope)?.updates, [Data([2])])
    }

    func testCompactionPreservesUnacknowledgedBytesAndRejectsStaleSnapshot() throws {
        let store = store()
        _ = try store.create(for: scope, checkpoint: baseline)
        _ = try store.append(Data([1]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
        let batch = try XCTUnwrap(store.outbox(for: scope))
        XCTAssertThrowsError(try store.compact(for: scope, checkpoint: Data([8]), baseRevision: 0))
        try store.compact(for: scope, checkpoint: Data([9]), baseRevision: 1)
        let compacted = try XCTUnwrap(store.restore(for: scope))
        XCTAssertEqual(compacted.checkpoint, Data([9]))
        XCTAssertTrue(compacted.updates.isEmpty)
        XCTAssertEqual(try store.outbox(for: scope)?.updates, [Data([1])])
        try store.acknowledge(batch)
        try store.compact(for: scope, checkpoint: Data([9]), baseRevision: 1)
        XCTAssertTrue(try XCTUnwrap(store.restore(for: scope)).manifest.journal.isEmpty)
    }

    func testEveryCreateAndAppendBoundaryRestoresOnlyACommittedRevision() throws {
        for operation in [ReplicaStore.Operation.create, .append] {
            for boundary in ReplicaStore.Boundary.commitBoundaries {
                let root = directory.appendingPathComponent(UUID().uuidString)
                let healthy = ReplicaStore(directory: root)
                if operation == .append { _ = try healthy.create(for: scope, checkpoint: baseline) }
                let crashing = ReplicaStore(directory: root) { op, point in
                    if op == operation && point == boundary { throw Interrupted.crash }
                }
                XCTAssertThrowsError(
                    try {
                        if operation == .create {
                            _ = try crashing.create(for: scope, checkpoint: baseline)
                        } else {
                            _ = try crashing.append(
                                Data([7]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
                        }
                    }(), "\(operation) at \(boundary)")
                let restored = try healthy.restore(for: scope)
                if operation == .create {
                    XCTAssertEqual(restored?.checkpoint, boundary.manifestIsVisible ? baseline : nil)
                } else {
                    XCTAssertEqual(restored?.manifest.revision, boundary.manifestIsVisible ? 1 : 0)
                    XCTAssertEqual(restored?.updates, boundary.manifestIsVisible ? [Data([7])] : [])
                }
            }
        }
    }

    func testEveryAckBoundaryRetainsOutboxUnlessAckManifestWasSwitched() throws {
        for boundary in ReplicaStore.Boundary.manifestBoundaries {
            let root = directory.appendingPathComponent(UUID().uuidString)
            let healthy = ReplicaStore(directory: root)
            _ = try healthy.create(for: scope, checkpoint: baseline)
            _ = try healthy.append(Data([7]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
            let batch = try XCTUnwrap(healthy.outbox(for: scope))
            let crashing = ReplicaStore(directory: root) { op, point in
                if op == .acknowledge && point == boundary { throw Interrupted.crash }
            }
            XCTAssertThrowsError(try crashing.acknowledge(batch))
            XCTAssertEqual(try healthy.restore(for: scope)?.manifest.outbox, boundary.manifestIsVisible ? [] : [1])
            try healthy.acknowledge(batch)
            XCTAssertNil(try healthy.outbox(for: scope))
        }
    }

    func testEveryCompactionBoundaryKeepsReplayAndUnsentOutbox() throws {
        for boundary in ReplicaStore.Boundary.commitBoundaries + [.obsoleteFilesRemoved] {
            let root = directory.appendingPathComponent(UUID().uuidString)
            let healthy = ReplicaStore(directory: root)
            _ = try healthy.create(for: scope, checkpoint: baseline)
            _ = try healthy.append(Data([7]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
            let crashing = ReplicaStore(directory: root) { op, point in
                if op == .compact && point == boundary { throw Interrupted.crash }
            }
            XCTAssertThrowsError(try crashing.compact(for: scope, checkpoint: Data([9]), baseRevision: 1))
            let restored = try XCTUnwrap(healthy.restore(for: scope))
            XCTAssertEqual(restored.checkpoint, boundary.manifestIsVisible ? Data([9]) : baseline)
            XCTAssertEqual(restored.updates, boundary.manifestIsVisible ? [] : [Data([7])])
            XCTAssertEqual(try healthy.outbox(for: scope)?.updates, [Data([7])])
        }
    }

    func testCorruptCommittedSegmentIsQuarantinedAndNeverReplayedOrOverwritten() throws {
        let store = store()
        _ = try store.create(for: scope, checkpoint: baseline)
        let manifest = try store.append(Data([7]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
        let folder = directory.appendingPathComponent(try scope.directoryName())
        let file = folder.appendingPathComponent(manifest.journal[0].file.name)
        try Data([8]).write(to: file)
        XCTAssertThrowsError(try store.restore(for: scope))
        XCTAssertThrowsError(try self.store().restore(for: scope))
        XCTAssertThrowsError(
            try store.append(Data([9]), for: scope, commandID: UUID(), baseRevision: 1, origin: .local))
        XCTAssertThrowsError(try store.create(for: scope, checkpoint: baseline))
        XCTAssertEqual(try Data(contentsOf: file), Data([8]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("Recovery/blocked").path))
    }

    func testFailedDiskAppendDoesNotAdvanceManifest() throws {
        let store = store()
        _ = try store.create(for: scope, checkpoint: baseline)
        // A regular file in place of the journal directory forces a real I/O
        // failure, independently of the injected interruption tests above.
        let folder = directory.appendingPathComponent(try scope.directoryName())
        try Data([0]).write(to: folder.appendingPathComponent("Journal"))
        XCTAssertThrowsError(
            try store.append(Data([1]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local))
        XCTAssertEqual(try store.restore(for: scope)?.manifest.revision, 0)
        XCTAssertNil(try store.outbox(for: scope))
    }

    func testDuplicateYjsReplayAndDeleteOnlyUpdateSurviveRelaunch() throws {
        let blocks = DocumentEngineTestCase.seedBlocks()
        let seed = BlockNoteYjs.encode(blocks, clientID: 1)
        let author = YDoc(clientID: 2)
        let reopened = YDoc(clientID: 3)
        defer {
            author.destroy()
            reopened.destroy()
        }
        try author.applyUpdate(YUpdateDecoder.decode(seed), origin: .remote)
        let writer = BlockNoteWriter(doc: author)
        let before = YStateEncoder.encodeStateVector(author)
        let update = try writer.replaceText(block: DocumentEngineTestCase.firstID, range: 0..<5, with: "")
        XCTAssertEqual(YStateEncoder.encodeStateVector(author), before, "deletion advances no struct clocks")
        let store = store()
        _ = try store.create(for: scope, checkpoint: seed)
        _ = try store.append(update, for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
        let restored = try XCTUnwrap(self.store().restore(for: scope))
        try reopened.applyUpdate(YUpdateDecoder.decode(restored.checkpoint), origin: .remote)
        for _ in 0..<2 {
            for bytes in restored.updates { try reopened.applyUpdate(YUpdateDecoder.decode(bytes), origin: .remote) }
        }
        XCTAssertEqual(
            YBlockProjection.project(reopened).blocks.map(BlockSnapshot.init),
            YBlockProjection.project(author).blocks.map(BlockSnapshot.init))
        let batch = try XCTUnwrap(store.outbox(for: scope))
        XCTAssertEqual(batch.updates, [update], "state-vector equality must not drop delete sets")
        try store.acknowledge(batch)
        XCTAssertNil(try self.store().outbox(for: scope))
    }

    func testPartialUncommittedFilesAreIgnoredAndNextAppendCanCommit() throws {
        let store = store()
        _ = try store.create(for: scope, checkpoint: baseline)
        let folder = directory.appendingPathComponent(try scope.directoryName())
        try Data([0xff]).write(to: folder.appendingPathComponent("interrupted.pending"))
        try Data([0xff]).write(to: folder.appendingPathComponent("\(UUID().uuidString).bin"))
        XCTAssertEqual(try self.store().restore(for: scope)?.manifest.revision, 0)
        _ = try store.append(Data([7]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
        XCTAssertEqual(try self.store().restore(for: scope)?.updates, [Data([7])])
    }

    func testMissingSegmentCorruptCheckpointAndCorruptManifestAllBlockReopen() throws {
        for damage in ["missingSegment", "checkpoint", "manifest"] {
            let root = directory.appendingPathComponent(UUID().uuidString)
            let store = ReplicaStore(directory: root)
            _ = try store.create(for: scope, checkpoint: baseline)
            let manifest = try store.append(Data([7]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
            let folder = root.appendingPathComponent(try scope.directoryName())
            if damage == "missingSegment" {
                try FileManager.default.removeItem(at: folder.appendingPathComponent(manifest.journal[0].file.name))
            } else {
                let name = damage == "checkpoint" ? manifest.checkpoint.name : "manifest.json"
                try Data([0xff]).write(to: folder.appendingPathComponent(name))
            }
            // The first read quarantines; every later read meets the sticky hold.
            for (expected, read) in [
                (ReplicaStoreError.corrupt, { _ = try store.restore(for: self.scope) }),
                (.quarantined, { _ = try store.outbox(for: self.scope) }),
                (.quarantined, { _ = try ReplicaStore(directory: root).restore(for: self.scope) }),
            ] as [(ReplicaStoreError, () throws -> Void)] {
                do {
                    try read()
                    XCTFail("damaged \(damage) must not reopen")
                } catch let error as ReplicaStoreError {
                    XCTAssertEqual(error, expected, damage)
                }
            }
            let recovery = folder.appendingPathComponent("Recovery")
            XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.appendingPathComponent("blocked").path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: recovery.path).isEmpty)
        }
    }

    func testDraftDirectoryIsBackupIncluded() throws {
        _ = try store().create(for: scope, checkpoint: baseline)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, false)
    }

    func testAccountServerOrgAndDocumentAreSeparateAndNoSignOutPurgeExists() throws {
        let store = store()
        _ = try store.create(for: scope, checkpoint: baseline)
        let alternatives = [
            ReplicaScope(
                serverOrigin: scope.serverOrigin, ownerUserID: UUID(), org: scope.org, documentID: scope.documentID),
            ReplicaScope(
                serverOrigin: "https://other.example", ownerUserID: scope.ownerUserID, org: scope.org,
                documentID: scope.documentID),
            ReplicaScope(
                serverOrigin: scope.serverOrigin, ownerUserID: scope.ownerUserID, org: "other",
                documentID: scope.documentID),
            ReplicaScope(
                serverOrigin: scope.serverOrigin, ownerUserID: scope.ownerUserID, org: scope.org, documentID: UUID()),
        ]
        for other in alternatives { XCTAssertNil(try store.restore(for: other)) }
        XCTAssertNotNil(try self.store().restore(for: scope))
    }

    func testCreateMarksOwnershipBeforeTheManifestIsVisible() throws {
        for boundary in ReplicaStore.Boundary.commitBoundaries {
            let root = directory.appendingPathComponent(UUID().uuidString)
            let ownership = ReplicaOwnershipStore(userDefaults: ownershipDefaults)
            let crashing = ReplicaStore(directory: root, ownershipStore: ownership) { op, point in
                if op == .create && point == boundary { throw Interrupted.crash }
            }
            XCTAssertThrowsError(try crashing.create(for: scope, checkpoint: baseline), "\(boundary)")
            // The marker is written before any payload, so a crash can never
            // leave a replica the classic writer could open.
            XCTAssertEqual(
                ownership.owner(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .owned(scope),
                "\(boundary)")
            let restored = try ReplicaStore(directory: root).restore(for: scope)
            XCTAssertEqual(restored?.checkpoint, boundary.manifestIsVisible ? baseline : nil, "\(boundary)")
        }
    }

    func testCreateRefusesWhenOwnershipCannotBeWritten() throws {
        ownershipDefaults.set(Data([0xff]), forKey: "dev.llun.Schrift.replicaOwnership")
        let (store, ownership) = ownedStore()
        do {
            _ = try store.create(for: scope, checkpoint: baseline)
            XCTFail("a replica must not exist without a marker")
        } catch ReplicaStoreError.ownershipUnavailable {}
        XCTAssertNil(try store.restore(for: scope))
        XCTAssertTrue(ownership.holdsUnreadableData)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.path), "no replica directory exists without a marker")
    }

    /// A replica folder that exists but cannot be listed holds unknown work: no scan reports it
    /// empty and no repair writes a marker from it. A missing folder holds nothing.
    func testAnUnlistableReplicaFolderIsUnknownNotEmpty() throws {
        let (store, ownership) = ownedStore()
        XCTAssertEqual(store.unsentScopes(), [])
        XCTAssertTrue(FileManager.default.createFile(atPath: directory.path, contents: Data()))

        XCTAssertNil(store.unsentScopes())
        XCTAssertFalse(store.repairOwnership())
        XCTAssertFalse(ownership.hasData)
    }

    func testLostMarkerDataWithReplicaFilesIsUnreadable() throws {
        let (store, ownership) = ownedStore()
        XCTAssertEqual(store.ownership(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .none)
        _ = try store.create(for: scope, checkpoint: baseline)
        XCTAssertEqual(store.ownership(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .owned(scope))
        // Marker data exists once any replica was created, even after every
        // marker is cleared, so its absence beside replica files means it was lost.
        try store.remove(for: scope)
        XCTAssertTrue(ownership.hasData)
        XCTAssertEqual(store.ownership(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .none)
        _ = try store.create(for: scope, checkpoint: baseline)
        ownershipDefaults.removeObject(forKey: "dev.llun.Schrift.replicaOwnership")
        XCTAssertEqual(store.ownership(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .unreadable)
        XCTAssertEqual(store.ownership(documentID: UUID(), serverOrigin: scope.serverOrigin), .unreadable)
    }

    func testRemoveClearsMarkerAndFilesAndIsIdempotent() throws {
        let (store, ownership) = ownedStore()
        _ = try store.create(for: scope, checkpoint: baseline)
        _ = try store.append(Data([1]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
        XCTAssertEqual(ownership.owner(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .owned(scope))
        try store.remove(for: scope)
        XCTAssertNil(try store.restore(for: scope))
        XCTAssertEqual(ownership.owner(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .none)
        // A second discard is a no-op, not an error.
        try store.remove(for: scope)
        XCTAssertEqual(ownership.owner(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .none)
    }

    func testRemoveWorksWhenQuarantined() throws {
        let (store, ownership) = ownedStore()
        _ = try store.create(for: scope, checkpoint: baseline)
        let manifest = try store.append(Data([7]), for: scope, commandID: UUID(), baseRevision: 0, origin: .local)
        let folder = directory.appendingPathComponent(try scope.directoryName())
        try Data([8]).write(to: folder.appendingPathComponent(manifest.journal[0].file.name))
        XCTAssertThrowsError(try store.restore(for: scope))
        // The user asked to discard this work; a sticky corruption hold must
        // not make it undeletable.
        try store.remove(for: scope)
        XCTAssertNil(try store.restore(for: scope))
        XCTAssertEqual(ownership.owner(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .none)
    }

    func testRemoveCrashBoundariesKeepTheSafeDirection() throws {
        for boundary in [ReplicaStore.Boundary.replicaRenamed, .ownershipCleared] {
            let root = directory.appendingPathComponent(UUID().uuidString)
            let ownership = ReplicaOwnershipStore(userDefaults: ownershipDefaults)
            let healthy = ReplicaStore(directory: root, ownershipStore: ownership)
            _ = try healthy.create(for: scope, checkpoint: baseline)
            let crashing = ReplicaStore(directory: root, ownershipStore: ownership) { op, point in
                if op == .remove && point == boundary { throw Interrupted.crash }
            }
            XCTAssertThrowsError(try crashing.remove(for: scope), "\(boundary)")
            // The replica is unreachable at both boundaries, so it can never be
            // replayed as a half-deleted edit.
            XCTAssertNil(try healthy.restore(for: scope), "\(boundary)")
            let expected: ReplicaOwnership = boundary == .replicaRenamed ? .owned(scope) : .none
            XCTAssertEqual(
                ownership.owner(documentID: scope.documentID, serverOrigin: scope.serverOrigin), expected,
                "\(boundary)")
            // A retry finishes the discard and clears the marker.
            try healthy.remove(for: scope)
            XCTAssertEqual(ownership.owner(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .none)
            XCTAssertNil(try healthy.restore(for: scope))
        }
    }

    func testRemoveWithoutOwnershipStoreStillRemovesFiles() throws {
        let store = store()
        _ = try store.create(for: scope, checkpoint: baseline)
        try store.remove(for: scope)
        XCTAssertNil(try store.restore(for: scope))
    }

    // MARK: - PR08a: the journal is serialized by the store, not the main actor

    /// A background actor appends while the main actor acknowledges and
    /// compacts. Every operation is atomic under the store's lock: the appends
    /// land once each and in order, the outbox is exactly the unacknowledged
    /// tail, and the replica restores.
    func testActorAppendsSerializeWithMainAcknowledgeAndCompact() async throws {
        let count = 200
        let store = store()
        let scope = scope
        _ = try store.create(for: scope, checkpoint: baseline)
        let writer = Task { try await JournalWriter().append(count, to: store, scope: scope) }
        let deadline = Date().addingTimeInterval(60)
        while try XCTUnwrap(store.manifest(for: scope)).revision < count, Date() < deadline {
            if let batch = try store.outbox(for: scope) { try store.acknowledge(batch) }
            let restored = try XCTUnwrap(store.restore(for: scope))
            do {
                // The toy checkpoint is every byte through its revision.
                try store.compact(
                    for: scope, checkpoint: restored.checkpoint + restored.updates.reduce(Data(), +),
                    baseRevision: restored.manifest.revision)
            } catch ReplicaStoreError.staleRevision {
                // An append landed between the restore and the compaction.
            }
            await Task.yield()
        }
        let appended = try await writer.value
        XCTAssertEqual(appended.map(\.revision), (1...UInt64(count)).map { $0 })

        let manifest = try XCTUnwrap(store.manifest(for: scope))
        XCTAssertEqual(manifest.revision, UInt64(count))
        XCTAssertEqual(manifest.outbox, (1...UInt64(count)).filter { $0 > manifest.httpAcknowledgedThrough })
        XCTAssertEqual(manifest.journal.map(\.sequence), manifest.journal.map(\.sequence).sorted())
        for entry in manifest.journal {
            XCTAssertEqual(entry.commandID, appended[Int(entry.sequence) - 1].commandID, "\(entry.sequence)")
        }
        let restored = try XCTUnwrap(store.restore(for: scope))
        XCTAssertEqual(
            restored.checkpoint + restored.updates.reduce(Data(), +),
            baseline + (0..<count).map(journalBytes).reduce(Data(), +), "every append once, in order")
        if let batch = try store.outbox(for: scope) { try store.acknowledge(batch) }
        XCTAssertNil(try store.outbox(for: scope))
    }

    /// An append interrupted off the main actor leaves only a committed
    /// revision, as on main, and the next append reads disk afresh.
    func testInterruptBoundariesHoldOffMain() async throws {
        let scope = scope
        for boundary in ReplicaStore.Boundary.commitBoundaries {
            let root = directory.appendingPathComponent(UUID().uuidString)
            let healthy = ReplicaStore(directory: root)
            _ = try healthy.create(for: scope, checkpoint: baseline)
            let crashing = ReplicaStore(directory: root) { op, point in
                if op == .append && point == boundary { throw Interrupted.crash }
            }
            do {
                _ = try await JournalWriter().append(1, to: crashing, scope: scope)
                XCTFail("\(boundary) did not interrupt")
            } catch Interrupted.crash {}
            let committed: UInt64 = boundary.manifestIsVisible ? 1 : 0
            let restored = try XCTUnwrap(healthy.restore(for: scope))
            XCTAssertEqual(restored.manifest.revision, committed, "\(boundary)")
            XCTAssertEqual(restored.updates, boundary.manifestIsVisible ? [journalBytes(0)] : [], "\(boundary)")
            let next = try await JournalWriter().append(1, to: healthy, scope: scope, from: Int(committed))
            XCTAssertEqual(next.map(\.revision), [committed + 1], "\(boundary)")
        }
    }

    func testBackupExclusionLifecycleTracksDirtyAndQuarantinedReplicas() throws {
        let store = store()
        _ = try store.create(for: scope, checkpoint: baseline)
        let folder = directory.appendingPathComponent(try scope.directoryName(), isDirectory: true)
        let isExcluded: () throws -> Bool = {
            var mutableFolder = folder
            mutableFolder.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
            return try mutableFolder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true
        }
        let rootValues = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertNotEqual(rootValues.isExcludedFromBackup, true)
        XCTAssertTrue(try isExcluded(), "fresh clean replica should be excluded from backup")

        // Remote append keeps replica clean and excluded.
        _ = try store.append(journalBytes(1), for: scope, commandID: UUID(), baseRevision: 0, origin: .remote)
        XCTAssertTrue(try isExcluded())

        // Local append makes outbox non-empty -> included in backup.
        _ = try store.append(journalBytes(2), for: scope, commandID: UUID(), baseRevision: 1, origin: .local)
        XCTAssertFalse(try isExcluded(), "dirty outbox replica must be included in backup")

        // Acknowledging the last outbox batch restores clean exclusion when provisional is clean.
        let batch = try XCTUnwrap(try store.outbox(for: scope))
        try store.acknowledge(batch)
        XCTAssertTrue(try isExcluded(), "cleaned replica should re-exclude from backup")

        // Non-empty provisional composition includes in backup; clearing re-excludes.
        try store.writeProvisionalRecoveries(
            [ProvisionalRecovery(commandID: UUID(), blockID: "b1", text: "draft", state: .composing)],
            for: scope
        )
        XCTAssertFalse(try isExcluded(), "non-empty provisional state must be included in backup")
        try store.writeProvisionalRecoveries([], for: scope)
        XCTAssertTrue(try isExcluded(), "clearing provisional state should re-exclude from backup")

        // Corrupting a clean replica triggers quarantine on restore and removes backup exclusion.
        let manifestURL = folder.appendingPathComponent("manifest.json")
        try Data("not-json".utf8).write(to: manifestURL, options: .atomic)
        XCTAssertThrowsError(try store.restore(for: scope))
        XCTAssertFalse(try isExcluded(), "quarantined/damaged replica must be included in backup")
    }

    @MainActor
    func testCopyReplicaPreservesCheckpointJournalProvisionalAndOwnershipIdempotently() throws {
        let (store, ownership) = ownedStore()
        let destinationScope = ReplicaScope(
            serverOrigin: scope.serverOrigin,
            ownerUserID: scope.ownerUserID,
            org: scope.org,
            documentID: UUID()
        )
        _ = try store.create(for: scope, checkpoint: baseline)
        let cmd1 = UUID()
        _ = try store.append(journalBytes(1), for: scope, commandID: cmd1, baseRevision: 0, origin: .local)
        let provisional = [ProvisionalRecovery(commandID: UUID(), blockID: "b1", text: "typing", state: .orphaned)]
        try store.writeProvisionalRecoveries(provisional, for: scope)

        let copied = try store.copyReplica(from: scope, to: destinationScope)
        XCTAssertEqual(copied.revision, 1)
        XCTAssertEqual(copied.outbox.count, 1)
        XCTAssertEqual(
            ownership.owner(documentID: destinationScope.documentID, serverOrigin: destinationScope.serverOrigin),
            .owned(destinationScope)
        )

        let restoredSource = try XCTUnwrap(try store.restore(for: scope))
        let restoredDest = try XCTUnwrap(try store.restore(for: destinationScope))
        XCTAssertEqual(restoredDest.checkpoint, restoredSource.checkpoint)
        XCTAssertEqual(restoredDest.updates, restoredSource.updates)
        XCTAssertEqual(store.provisionalRecoveries(for: destinationScope), provisional)

        // Second copy when destination already exists is idempotent.
        let idempotent = try store.copyReplica(from: scope, to: destinationScope)
        XCTAssertEqual(idempotent.revision, 1)
    }

    @MainActor
    func testPurgeCleanReplicasCoversEveryAccountAndKeepsDirtyProvisionalProtectedAndUnreadable() throws {
        let (store, _) = ownedStore()
        let userID = try XCTUnwrap(scope.ownerUserID)
        let cleanID = UUID()
        let dirtyOutboxID = UUID()
        let provisionalID = UUID()
        let keptID = UUID()
        let corruptID = UUID()
        let otherUserID = UUID()

        let makeScope: (UUID, UUID) -> ReplicaScope = { docID, owner in
            ReplicaScope(serverOrigin: self.scope.serverOrigin, ownerUserID: owner, org: "docs", documentID: docID)
        }

        let cleanScope = makeScope(cleanID, userID)
        let dirtyScope = makeScope(dirtyOutboxID, userID)
        let provisionalScope = makeScope(provisionalID, userID)
        let keptScope = makeScope(keptID, userID)
        let corruptScope = makeScope(corruptID, userID)
        let otherUserScope = makeScope(UUID(), otherUserID)
        let otherUserDirtyScope = makeScope(UUID(), otherUserID)
        let otherServerScope = ReplicaScope(
            serverOrigin: "https://other.example.org", ownerUserID: otherUserID, org: "docs", documentID: UUID())

        for s in [
            cleanScope, dirtyScope, provisionalScope, keptScope, corruptScope, otherUserScope, otherUserDirtyScope,
            otherServerScope,
        ] {
            _ = try store.create(for: s, checkpoint: baseline)
        }
        for s in [dirtyScope, otherUserDirtyScope] {
            _ = try store.append(journalBytes(1), for: s, commandID: UUID(), baseRevision: 0, origin: .local)
        }
        try store.writeProvisionalRecoveries(
            [ProvisionalRecovery(commandID: UUID(), blockID: "b1", text: "uncommitted", state: .composing)],
            for: provisionalScope
        )
        let corruptFolder = directory.appendingPathComponent(try corruptScope.directoryName(), isDirectory: true)
        try Data("bad".utf8).write(to: corruptFolder.appendingPathComponent("manifest.json"), options: .atomic)

        store.purgeCleanReplicas(keepingDocumentIDs: [keptID])

        XCTAssertNil(try store.restore(for: cleanScope))
        XCTAssertNotNil(try store.restore(for: dirtyScope))
        XCTAssertNotNil(try store.restore(for: provisionalScope))
        XCTAssertNotNil(try store.restore(for: keptScope))
        XCTAssertNil(try store.restore(for: otherUserScope))
        XCTAssertNil(try store.restore(for: otherServerScope))
        XCTAssertNotNil(try store.restore(for: otherUserDirtyScope))
        var mutableCorruptFolder = corruptFolder
        mutableCorruptFolder.removeCachedResourceValue(forKey: .isExcludedFromBackupKey)
        let corruptExcluded = try mutableCorruptFolder.resourceValues(forKeys: [.isExcludedFromBackupKey])
            .isExcludedFromBackup
        XCTAssertFalse(corruptExcluded == true, "unreadable replica folder must be preserved and kept backed up")
    }

    @MainActor
    func testMigrateLocalReplicaReplacesEmptyUnmigratedDestinationAndRefusesNonEmptyUnmigratedDestination() throws {
        let (store, ownership) = ownedStore()
        let emptyDestScope = ReplicaScope(
            serverOrigin: scope.serverOrigin, ownerUserID: scope.ownerUserID, org: scope.org, documentID: UUID())
        let nonEmptyDestScope = ReplicaScope(
            serverOrigin: scope.serverOrigin, ownerUserID: scope.ownerUserID, org: scope.org, documentID: UUID())

        let localCheckpoint = MarkdownYjs.encode(markdown: "Offline local content", serverOrigin: scope.serverOrigin)
        _ = try store.create(for: scope, checkpoint: localCheckpoint)
        let localRestored = try XCTUnwrap(try store.restore(for: scope))
        let fullState = try ReplicaSaveAdapter.fullState(localRestored)

        // 1. Existing clean/empty unmigrated destination must be replaced with local fullState.
        let emptyServerCheckpoint = MarkdownYjs.encode(markdown: "", serverOrigin: scope.serverOrigin)
        let emptyManifest = try store.create(for: emptyDestScope, checkpoint: emptyServerCheckpoint)
        let migrated = try store.migrateLocalReplica(from: scope, to: emptyDestScope, fullState: fullState)
        XCTAssertNotEqual(migrated.generation, emptyManifest.generation)
        XCTAssertEqual(migrated.outbox, [1])
        XCTAssertEqual(
            ownership.owner(documentID: emptyDestScope.documentID, serverOrigin: scope.serverOrigin),
            .owned(emptyDestScope))
        let restoredMigrated = try XCTUnwrap(try store.restore(for: emptyDestScope))
        XCTAssertEqual(restoredMigrated.checkpoint, Data([0, 0]))
        XCTAssertEqual(restoredMigrated.updates, [fullState])

        // Calling again returns the already-migrated replica idempotently.
        let idempotent = try store.migrateLocalReplica(from: scope, to: emptyDestScope, fullState: fullState)
        XCTAssertEqual(idempotent.generation, migrated.generation)

        // 2. Existing non-empty unmigrated destination must not be overwritten.
        let nonEmptyCheckpoint = MarkdownYjs.encode(markdown: "Server text", serverOrigin: scope.serverOrigin)
        _ = try store.create(for: nonEmptyDestScope, checkpoint: nonEmptyCheckpoint)
        XCTAssertThrowsError(try store.migrateLocalReplica(from: scope, to: nonEmptyDestScope, fullState: fullState)) {
            error in
            XCTAssertEqual(error as? ReplicaStoreError, .alreadyExists)
        }
        let preserved = try XCTUnwrap(try store.restore(for: nonEmptyDestScope))
        XCTAssertEqual(preserved.checkpoint, nonEmptyCheckpoint)
    }

    @MainActor
    func testEvictCleanReplicasOverByteLimitEvictsLeastRecentlyOpenedAndProtectsDirtyOpenAndUnreadable() throws {
        let (store, ownership) = ownedStore()
        let makeScope: (UUID) -> ReplicaScope = { docID in
            ReplicaScope(
                serverOrigin: self.scope.serverOrigin, ownerUserID: self.scope.ownerUserID, org: "docs",
                documentID: docID)
        }
        let oldestClean = makeScope(UUID())
        let middleClean = makeScope(UUID())
        let newestClean = makeScope(UUID())
        let openClean = makeScope(UUID())
        let dirtyOutbox = makeScope(UUID())
        let provisional = makeScope(UUID())
        let protectedDoc = makeScope(UUID())
        let unreadable = makeScope(UUID())

        let payload = Data(repeating: 0x41, count: 2048)
        for s in [oldestClean, middleClean, newestClean, openClean, dirtyOutbox, provisional, protectedDoc, unreadable]
        {
            _ = try store.create(for: s, checkpoint: payload)
        }
        _ = try store.append(journalBytes(1), for: dirtyOutbox, commandID: UUID(), baseRevision: 0, origin: .local)
        try store.writeProvisionalRecoveries(
            [ProvisionalRecovery(commandID: UUID(), blockID: "b1", text: "draft", state: .composing)],
            for: provisional)
        let unreadableFolder = directory.appendingPathComponent(try unreadable.directoryName(), isDirectory: true)
        try Data("damaged".utf8).write(to: unreadableFolder.appendingPathComponent("manifest.json"), options: .atomic)

        let totalBefore = store.totalByteCount()
        let oldestBytes = store.byteCount(for: oldestClean)
        let middleBytes = store.byteCount(for: middleClean)
        XCTAssertGreaterThan(oldestBytes, 2048)
        // Cap leaves room for everything except oldestClean + middleClean.
        let cap = totalBefore - oldestBytes - middleBytes

        let lastOpened: [String: Date] = [
            try oldestClean.directoryName(): Date(timeIntervalSince1970: 100),
            try middleClean.directoryName(): Date(timeIntervalSince1970: 200),
            try newestClean.directoryName(): Date(timeIntervalSince1970: 300),
            try openClean.directoryName(): Date(timeIntervalSince1970: 50),
            try dirtyOutbox.directoryName(): Date(timeIntervalSince1970: 10),
            try provisional.directoryName(): Date(timeIntervalSince1970: 20),
            try protectedDoc.directoryName(): Date(timeIntervalSince1970: 30),
        ]

        let evicted = store.evictCleanReplicas(
            overByteLimit: cap,
            keepingDocumentIDs: [protectedDoc.documentID],
            keepingScopes: [openClean],
            lastOpened: lastOpened)

        XCTAssertEqual(evicted, [oldestClean, middleClean])
        XCTAssertLessThanOrEqual(store.totalByteCount(), cap)
        XCTAssertNil(try store.restore(for: oldestClean))
        XCTAssertNil(try store.restore(for: middleClean))
        XCTAssertEqual(
            ownership.owner(documentID: oldestClean.documentID, serverOrigin: scope.serverOrigin), .none,
            "eviction must clear the ownership marker")
        XCTAssertEqual(
            ownership.owner(documentID: middleClean.documentID, serverOrigin: scope.serverOrigin), .none,
            "eviction must clear the ownership marker")

        XCTAssertNotNil(try store.restore(for: newestClean))
        XCTAssertNotNil(try store.restore(for: openClean))
        XCTAssertNotNil(try store.restore(for: dirtyOutbox))
        XCTAssertNotNil(try store.restore(for: provisional))
        XCTAssertNotNil(try store.restore(for: protectedDoc))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unreadableFolder.path))
    }
}

/// Two bytes per journal update, so every one is distinct.
private func journalBytes(_ index: Int) -> Data { Data([UInt8(index >> 8), UInt8(index & 0xff)]) }

/// Appends from an actor, off the main actor.
private actor JournalWriter {
    func append(
        _ count: Int, to store: ReplicaStore, scope: ReplicaScope, from start: Int = 0
    ) throws -> [(revision: UInt64, commandID: UUID)] {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return try (start..<start + count).map { index in
            let id = UUID()
            let manifest = try store.append(
                journalBytes(index), for: scope, commandID: id, baseRevision: UInt64(index), origin: .local)
            return (manifest.revision, id)
        }
    }
}

extension ReplicaStore.Boundary {
    fileprivate static let manifestBoundaries: [Self] = [
        .manifestWritten, .manifestFlushed, .manifestSwitched, .manifestDirectoryFlushed,
    ]
    fileprivate static let commitBoundaries: [Self] =
        [
            .payloadWritten, .payloadFlushed, .payloadDirectoryFlushed,
        ] + manifestBoundaries
    fileprivate var manifestIsVisible: Bool {
        self == .manifestSwitched || self == .manifestDirectoryFlushed || self == .obsoleteFilesRemoved
    }
}
