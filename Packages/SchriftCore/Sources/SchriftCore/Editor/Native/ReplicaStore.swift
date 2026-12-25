import Darwin
import Foundation
import Synchronization

public enum ReplicaStoreError: Error, Equatable {
    case invalidScope, alreadyExists, missingReplica, staleRevision, reusedCommand
    case unsupportedFormat, corrupt, quarantined, invalidAcknowledgment
    /// The durable owner marker could not be written, so creating a replica
    /// would leave it invisible to the read-only route.
    case ownershipUnavailable
}

/// Draft and offline-copy storage for native replicas. Dirty, provisional,
/// conflicted, open, or unreadable replicas are never automatically evicted;
/// `purgeCleanReplicas` and `evictCleanReplicas` only remove clean, synced
/// copies, and `remove(for:)` is used for explicit discards (keep-server-version,
/// discard pending work, document deletion).
/// One lock (`io`, shared by every instance) serializes each read/modify/switch,
/// including independently constructed store instances, so the journal entry
/// points (append, restore, manifest, outbox, acknowledge, compact and the
/// provisional file) are callable from any isolation domain (PR08a). Operations
/// that touch the ownership marker (create, remove, repair, set-aside, purge,
/// evict) stay on the main actor and take the same lock. It is not recursive:
/// only public entry points lock, and private helpers assume it is held, so a
/// public method never calls another. Raw files are immutable; an incomplete
/// unreferenced file is not an edit.
public final class ReplicaStore: Sendable {
    // shortcut: fixed 100 MB cap for clean replica LRU eviction rather than a dynamic device-storage budget.
    public static let defaultCleanReplicaByteLimit = 100 * 1024 * 1024
    public enum Operation: Equatable, Sendable { case create, append, acknowledge, compact, remove, provisional }
    public enum Boundary: Equatable, Sendable {
        case payloadWritten, payloadFlushed, payloadDirectoryFlushed
        case manifestWritten, manifestFlushed, manifestSwitched, manifestDirectoryFlushed
        case obsoleteFilesRemoved
        case replicaRenamed, ownershipCleared
    }

    private struct Envelope: Codable {
        public let manifest: Data
        let digest: String
    }

    private static let io = Mutex(())
    private let directory: URL
    private var fileManager: FileManager { .default }
    /// The durable "native owns this document" marker. Optional so component
    /// tests can exercise raw storage without UserDefaults; production always
    /// injects one.
    let ownershipStore: ReplicaOwnershipStore?
    /// Runs while the journal lock is held: a hook must never call back into any store.
    /// Throwing at a boundary models a process interruption. No catch rewinds
    /// an already switched manifest; the next operation reads disk afresh.
    private let interrupt: (@Sendable (Operation, Boundary) throws -> Void)?
    private let coordinatorHasUnsyncedMetadata = Mutex<(@Sendable (UUID) -> Bool)?>(nil)

    public init(
        directory: URL? = nil, ownershipStore: ReplicaOwnershipStore? = nil,
        interrupt: (@Sendable (Operation, Boundary) throws -> Void)? = nil
    ) {
        self.directory =
            directory
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("dev.llun.Schrift/ReplicaDrafts", isDirectory: true)
        self.ownershipStore = ownershipStore
        self.interrupt = interrupt
    }

    /// Registers the coordinator's check for unsynced `UserDefaults` / in-memory metadata
    /// keyed by `documentID`, so `ReplicaStore` never excludes a folder from backup while
    /// backup-included coordinator records still depend on it.
    public func setCoordinatorHasUnsyncedMetadata(_ predicate: @escaping @Sendable (UUID) -> Bool) {
        coordinatorHasUnsyncedMetadata.withLock { $0 = predicate }
    }

    private func isCoordinatorDirty(_ documentID: UUID) -> Bool {
        coordinatorHasUnsyncedMetadata.withLock { $0?(documentID) } ?? false
    }

    private func canExcludeFromBackupLocked(manifest: ReplicaManifest, folder: URL) -> Bool {
        guard manifest.outbox.isEmpty,
            isProvisionalCleanLocked(in: folder, committed: Set(manifest.journal.map(\.commandID)))
        else { return false }
        return !isCoordinatorDirty(manifest.scope.documentID)
    }

    /// Re-evaluates `isExcludedFromBackup` for `scope` after coordinator metadata changes.
    public func refreshBackupExclusion(for scope: ReplicaScope) {
        Self.io.withLock { _ in
            guard let folder = try? folder(for: scope) else { return }
            guard let manifest = try? readManifest(for: scope) else {
                if fileManager.fileExists(atPath: folder.path) {
                    setBackupExcluded(false, on: folder)
                }
                return
            }
            setBackupExcluded(canExcludeFromBackupLocked(manifest: manifest, folder: folder), on: folder)
        }
    }

    /// The durable owner marker's answer, failing closed when the marker data is
    /// gone but replica files exist: then ownership is unknown, not absent.
    @MainActor
    public func ownership(documentID: UUID, serverOrigin: String) -> ReplicaOwnership {
        guard let ownershipStore else { return .none }
        let owner = ownershipStore.owner(documentID: documentID, serverOrigin: serverOrigin)
        if owner == .none, !ownershipStore.hasData, fileManager.fileExists(atPath: directory.path) {
            return .unreadable
        }
        return owner
    }

    /// Marker data is missing or does not decode while replica files exist, so
    /// every document is read-only until the marker is rebuilt.
    @MainActor
    public var needsOwnershipRepair: Bool {
        guard let ownershipStore else { return false }
        if ownershipStore.holdsUnreadableData { return true }
        return !ownershipStore.hasData && fileManager.fileExists(atPath: directory.path)
    }

    /// Rebuild the owner marker from the scoped manifests on disk and the scopes
    /// native drafts reference (`draftScopes`; a draft's work is native even when
    /// its folder is gone). Only the explicit Profile recovery action calls this;
    /// routine writes never overwrite unreadable marker data. Returns whether
    /// the marker is now readable.
    ///
    /// A folder without a manifest or quarantine never committed an edit (a
    /// crash inside `create`), so it claims nothing. A folder that is
    /// quarantined, damaged or in a newer format cannot name its document, so
    /// nothing is written: a rebuilt marker would call that document classic.
    /// Two scopes for one document resolve to the drafted one, else the only one
    /// with unsent edits; anything still ambiguous also writes nothing. Both
    /// refusals keep every document read-only, the fail-closed direction.
    @MainActor
    @discardableResult
    public func repairOwnership(draftScopes: [ReplicaScope] = []) -> Bool {
        Self.io.withLock { _ in repairOwnershipLocked(draftScopes: draftScopes) }
    }

    @MainActor
    private func repairOwnershipLocked(draftScopes: [ReplicaScope]) -> Bool {
        guard let ownershipStore else { return false }
        var candidates = draftScopes.map { (scope: $0, hasOutbox: false) }
        guard let folders = listedReplicaFolders() else { return false }
        for entry in folders {
            switch read(folder: entry) {
            case .uncommitted: continue
            case .unreadable: return false
            case .manifest(let manifest): candidates.append((manifest.scope, !manifest.outbox.isEmpty))
            }
        }
        var scopes: [ReplicaScope] = []
        let byDocument = Dictionary(grouping: candidates) { "\($0.scope.serverOrigin)|\($0.scope.documentID)" }
        for group in byDocument.values {
            var distinct: [ReplicaScope] = []
            for candidate in group where !distinct.contains(candidate.scope) { distinct.append(candidate.scope) }
            let unsent = group.filter(\.hasOutbox).map(\.scope)
            if distinct.count == 1 {
                scopes.append(distinct[0])
            } else if let drafted = distinct.first(where: { draftScopes.contains($0) }) {
                scopes.append(drafted)  // one document has at most one draft
            } else if unsent.count == 1 {
                scopes.append(unsent[0])
            } else {
                return false
            }
        }
        return ownershipStore.repair(from: scopes)
    }

    /// Folders that block `repairOwnership`: quarantined, damaged or in a newer format.
    public var hasUnreadableFolders: Bool {
        Self.io.withLock { _ in
            replicaFolders().contains { if case .unreadable = read(folder: $0) { true } else { false } }
        }
    }

    /// The Profile recovery's way out of a folder no repair can read. Each one is
    /// moved, bytes intact, into `ReplicaDraftsSetAside` beside this store, which
    /// nothing reads as a replica; its document then follows its draft (read-only)
    /// or, with none, the server. Returns false if any move failed.
    @MainActor
    @discardableResult
    public func setAsideUnreadableFolders() -> Bool {
        Self.io.withLock { _ in setAsideUnreadableFoldersLocked() }
    }

    private func setAsideUnreadableFoldersLocked() -> Bool {
        let unreadable = replicaFolders().filter { if case .unreadable = read(folder: $0) { true } else { false } }
        guard !unreadable.isEmpty else { return true }
        let setAside = directory.deletingLastPathComponent()
            .appendingPathComponent("ReplicaDraftsSetAside", isDirectory: true)
        do {
            try ensureDirectory(setAside)
            for folder in unreadable {
                try renameFile(
                    folder, to: setAside.appendingPathComponent("\(folder.lastPathComponent).\(UUID().uuidString)"))
            }
            try syncDirectory(setAside)
            try syncDirectory(directory)
            return true
        } catch {
            return false
        }
    }

    private enum FolderRead {
        /// No manifest and no quarantine: a crash inside `create`, which claims nothing.
        case uncommitted
        case unreadable
        case manifest(ReplicaManifest)
    }

    private func replicaFolders() -> [URL] { listedReplicaFolders() ?? [] }

    /// nil when the store's folder exists but cannot be listed: what it holds is then unknown,
    /// not absent. A missing folder holds nothing.
    private func listedReplicaFolders() -> [URL]? {
        guard fileManager.fileExists(atPath: directory.path) else { return [] }
        guard let entries = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return nil }
        return entries.filter { $0.pathExtension != "removed" }
    }

    /// Reads without quarantining: repair and set-aside must not change a folder.
    private func read(folder entry: URL) -> FolderRead {
        let file = entry.appendingPathComponent("manifest.json")
        let blocked = entry.appendingPathComponent("Recovery/blocked")
        guard fileManager.fileExists(atPath: file.path) || fileManager.fileExists(atPath: blocked.path) else {
            return .uncommitted
        }
        guard !fileManager.fileExists(atPath: blocked.path),
            let bytes = try? Data(contentsOf: file),
            let envelope = try? JSONDecoder().decode(Envelope.self, from: bytes),
            replicaDigest(envelope.manifest) == envelope.digest,
            let manifest = try? JSONDecoder().decode(ReplicaManifest.self, from: envelope.manifest),
            manifest.formatVersion == ReplicaManifest.currentFormat, isValid(manifest),
            // A folder claims only the scope its name was derived from.
            (try? folder(for: manifest.scope).lastPathComponent) == entry.lastPathComponent
        else { return .unreadable }
        return .manifest(manifest)
    }

    /// Clear this scope's marker when it has no replica: a crash between
    /// marking and the first manifest. Refuses while a manifest or a
    /// quarantine hold exists; the coordinator also requires no draft.
    @MainActor
    @discardableResult
    public func clearOwnership(for scope: ReplicaScope) -> Bool {
        Self.io.withLock { _ in
            do {
                guard try readManifest(for: scope) == nil else { return false }
            } catch {
                return false
            }
            return ownershipStore?.clear(scope) ?? true
        }
    }

    @MainActor
    public func create(for scope: ReplicaScope, checkpoint: Data) throws -> ReplicaManifest {
        try Self.io.withLock { _ in try createLocked(for: scope, checkpoint: checkpoint) }
    }

    @MainActor
    private func createLocked(for scope: ReplicaScope, checkpoint: Data) throws -> ReplicaManifest {
        guard try readManifest(for: scope) == nil else { throw ReplicaStoreError.alreadyExists }
        let folder = try folder(for: scope)
        // Mark ownership before any replica file or directory exists. A crash can
        // then leave a marker without a replica (read-only, safe), never a replica
        // without a marker (which the classic writer could overwrite), and an
        // existing root without marker data always means the marker was lost.
        guard ownershipStore?.mark(scope) ?? true else { throw ReplicaStoreError.ownershipUnavailable }
        try ensureDirectory(folder)
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try root.setResourceValues(values)
        let file = try writePayload(checkpoint, in: folder, journal: false, operation: .create)
        let manifest = ReplicaManifest(
            formatVersion: ReplicaManifest.currentFormat, scope: scope, generation: UUID(), revision: 0,
            checkpointSequence: 0, checkpoint: file, journal: [], outbox: [], httpAcknowledgedThrough: 0,
            projectionCacheVersion: 1)
        setBackupExcluded(canExcludeFromBackupLocked(manifest: manifest, folder: folder), on: folder)
        try switchManifest(manifest, in: folder, operation: .create)
        return manifest
    }

    /// Copies a verified replica cleanly from `sourceScope` to `destinationScope`
    /// (preserving generation, revision, checkpoint, journal, outbox, and provisional
    /// entries) and marks `destinationScope` ownership without removing `sourceScope`.
    /// Idempotent when `destinationScope` already holds a valid replica.
    @MainActor
    public func copyReplica(from sourceScope: ReplicaScope, to destinationScope: ReplicaScope) throws -> ReplicaManifest
    {
        try Self.io.withLock { _ in try copyReplicaLocked(from: sourceScope, to: destinationScope) }
    }

    @MainActor
    private func copyReplicaLocked(from sourceScope: ReplicaScope, to destinationScope: ReplicaScope) throws
        -> ReplicaManifest
    {
        if let existing = try readManifest(for: destinationScope) {
            guard try restoreLocked(for: destinationScope) != nil else { throw ReplicaStoreError.corrupt }
            guard ownershipStore?.mark(destinationScope) ?? true else { throw ReplicaStoreError.ownershipUnavailable }
            return existing
        }
        guard let sourceManifest = try readManifest(for: sourceScope) else { throw ReplicaStoreError.missingReplica }
        let sourceFolder = try folder(for: sourceScope)
        let checkpointBytes = try readPayload(sourceManifest.checkpoint, for: sourceScope)
        var journalPayloads: [(entry: ReplicaJournalEntry, bytes: Data)] = []
        journalPayloads.reserveCapacity(sourceManifest.journal.count)
        for entry in sourceManifest.journal {
            journalPayloads.append((entry, try readPayload(entry.file, for: sourceScope)))
        }
        let provisionalFile = sourceFolder.appendingPathComponent("provisional.json")
        var provisionalBytes: Data?
        if fileManager.fileExists(atPath: provisionalFile.path) {
            let bytes = try Data(contentsOf: provisionalFile)
            guard (try? JSONDecoder().decode([ProvisionalRecovery].self, from: bytes)) != nil else {
                throw ReplicaStoreError.corrupt
            }
            provisionalBytes = bytes
        }
        let committed = Set(sourceManifest.journal.map(\.commandID))
        let destinationIsClean =
            sourceManifest.outbox.isEmpty
            && isProvisionalCleanLocked(in: sourceFolder, committed: committed)
            && !isCoordinatorDirty(destinationScope.documentID)

        guard ownershipStore?.mark(destinationScope) ?? true else { throw ReplicaStoreError.ownershipUnavailable }
        let destinationFolder = try folder(for: destinationScope)
        try ensureDirectory(destinationFolder)
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try root.setResourceValues(values)
        setBackupExcluded(destinationIsClean, on: destinationFolder)

        try writeAtomicPayload(
            checkpointBytes, to: try payloadURL(sourceManifest.checkpoint, in: destinationFolder), in: destinationFolder
        )
        if !journalPayloads.isEmpty {
            let journalDir = destinationFolder.appendingPathComponent("Journal", isDirectory: true)
            try ensureDirectory(journalDir)
            for (entry, bytes) in journalPayloads {
                try writeAtomicPayload(bytes, to: try payloadURL(entry.file, in: destinationFolder), in: journalDir)
            }
            try syncDirectory(journalDir)
        }
        if let provisionalBytes {
            try writeAtomicPayload(
                provisionalBytes, to: destinationFolder.appendingPathComponent("provisional.json"),
                in: destinationFolder)
        }
        try syncDirectory(destinationFolder)

        let destinationManifest = ReplicaManifest(
            formatVersion: sourceManifest.formatVersion, scope: destinationScope,
            generation: sourceManifest.generation, revision: sourceManifest.revision,
            checkpointSequence: sourceManifest.checkpointSequence, checkpoint: sourceManifest.checkpoint,
            journal: sourceManifest.journal, outbox: sourceManifest.outbox,
            httpAcknowledgedThrough: sourceManifest.httpAcknowledgedThrough,
            projectionCacheVersion: sourceManifest.projectionCacheVersion)
        try switchManifest(destinationManifest, in: destinationFolder, operation: .create)
        return destinationManifest
    }

    /// Promotes a locally-created replica onto `destinationScope` with an empty `(0, 0)`
    /// checkpoint and the complete Yjs `fullState` as sequence 1 in `outbox`, so the first
    /// `PATCH` to the fresh server YDoc sends every initial and edited struct atomically.
    @MainActor
    public func migrateLocalReplica(
        from sourceScope: ReplicaScope, to destinationScope: ReplicaScope, fullState: Data
    ) throws -> ReplicaManifest {
        try Self.io.withLock { _ in
            try migrateLocalReplicaLocked(from: sourceScope, to: destinationScope, fullState: fullState)
        }
    }

    @MainActor
    private func migrateLocalReplicaLocked(
        from sourceScope: ReplicaScope, to destinationScope: ReplicaScope, fullState: Data
    ) throws -> ReplicaManifest {
        guard let sourceManifest = try readManifest(for: sourceScope) else { throw ReplicaStoreError.missingReplica }
        _ = try restoreLocked(for: sourceScope)
        let sourceFolder = try folder(for: sourceScope)
        let provisionalFile = sourceFolder.appendingPathComponent("provisional.json")
        var provisionalBytes: Data?
        if fileManager.fileExists(atPath: provisionalFile.path) {
            let bytes = try Data(contentsOf: provisionalFile)
            guard (try? JSONDecoder().decode([ProvisionalRecovery].self, from: bytes)) != nil else {
                throw ReplicaStoreError.corrupt
            }
            provisionalBytes = bytes
        }

        let destinationFolder = try folder(for: destinationScope)
        var replacedObsoleteFiles: [ReplicaFile] = []
        var removeStaleProvisional = false
        if let existing = try readManifest(for: destinationScope) {
            guard let existingRestore = try restoreLocked(for: destinationScope) else {
                throw ReplicaStoreError.corrupt
            }
            if isMigratedDestinationLocked(existing, restore: existingRestore, from: sourceScope, fullState: fullState)
            {
                guard ownershipStore?.mark(destinationScope) ?? true else {
                    throw ReplicaStoreError.ownershipUnavailable
                }
                return existing
            }
            let committed = Set(existing.journal.map(\.commandID))
            guard existing.outbox.isEmpty,
                isProvisionalCleanLocked(in: destinationFolder, committed: committed),
                ReplicaSaveAdapter.isContentEmpty(existingRestore, interlinkingOrigin: destinationScope.serverOrigin)
            else {
                throw ReplicaStoreError.alreadyExists
            }
            replacedObsoleteFiles = [existing.checkpoint] + existing.journal.map(\.file)
            removeStaleProvisional =
                provisionalBytes == nil
                && fileManager.fileExists(atPath: destinationFolder.appendingPathComponent("provisional.json").path)
        }

        guard ownershipStore?.mark(destinationScope) ?? true else { throw ReplicaStoreError.ownershipUnavailable }
        try ensureDirectory(destinationFolder)
        var root = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try root.setResourceValues(values)
        setBackupExcluded(false, on: destinationFolder)

        let checkpointFile = try writePayload(Data([0, 0]), in: destinationFolder, journal: false, operation: .create)
        let entryFile = try writePayload(fullState, in: destinationFolder, journal: true, operation: .create)
        if let provisionalBytes {
            try writeAtomicPayload(
                provisionalBytes, to: destinationFolder.appendingPathComponent("provisional.json"),
                in: destinationFolder)
        }
        try syncDirectory(destinationFolder)

        let entry = ReplicaJournalEntry(sequence: 1, commandID: UUID(), origin: .local, file: entryFile)
        let destinationManifest = ReplicaManifest(
            formatVersion: ReplicaManifest.currentFormat, scope: destinationScope,
            generation: UUID(), revision: 1, checkpointSequence: 0, checkpoint: checkpointFile,
            journal: [entry], outbox: [1], httpAcknowledgedThrough: 0,
            projectionCacheVersion: sourceManifest.projectionCacheVersion,
            migratedFromLocalID: sourceScope.documentID)
        try switchManifest(destinationManifest, in: destinationFolder, operation: .create)
        if !replacedObsoleteFiles.isEmpty || removeStaleProvisional {
            let retained = Set([checkpointFile.name, entryFile.name])
            for obsolete in replacedObsoleteFiles where !retained.contains(obsolete.name) {
                if let url = try? payloadURL(obsolete, in: destinationFolder) {
                    try? fileManager.removeItem(at: url)
                }
            }
            if removeStaleProvisional {
                try? fileManager.removeItem(at: destinationFolder.appendingPathComponent("provisional.json"))
            }
            try? syncDirectory(destinationFolder)
        }
        return destinationManifest
    }

    private func isMigratedDestinationLocked(
        _ existing: ReplicaManifest, restore: ReplicaRestore, from sourceScope: ReplicaScope, fullState: Data
    ) -> Bool {
        if let marker = existing.migratedFromLocalID {
            return marker == sourceScope.documentID
        }
        return restore.checkpoint == Data([0, 0])
            && existing.journal.first?.file.digest == replicaDigest(fullState)
    }

    private func writeAtomicPayload(_ bytes: Data, to destination: URL, in folder: URL) throws {
        let temporary = folder.appendingPathComponent("\(UUID().uuidString).pending")
        try writeFlushed(bytes, to: temporary)
        try renameFile(temporary, to: destination)
    }

    /// Total regular-file bytes across all non-tombstone replica folders on disk.
    func totalByteCount() -> Int {
        Self.io.withLock { _ in
            replicaFolders().reduce(0) { $0 + folderByteCountLocked($1) }
        }
    }

    /// Regular-file bytes in `scope`'s folder on disk, or 0 if it does not exist.
    public func byteCount(for scope: ReplicaScope) -> Int {
        Self.io.withLock { _ in
            guard let folder = try? folder(for: scope), fileManager.fileExists(atPath: folder.path) else { return 0 }
            return folderByteCountLocked(folder)
        }
    }

    private func folderByteCountLocked(_ folder: URL) -> Int {
        guard
            let enumerator = fileManager.enumerator(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: []
            )
        else { return 0 }
        var total = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                values.isRegularFile == true,
                let size = values.fileSize
            else { continue }
            total += size
        }
        return total
    }

    private func isCleanLocked(
        manifest: ReplicaManifest, in folder: URL, keepingDocumentIDs: Set<UUID>,
        keepingScopes: Set<ReplicaScope> = []
    ) -> Bool {
        let committed = Set(manifest.journal.map(\.commandID))
        return !keepingDocumentIDs.contains(manifest.scope.documentID)
            && !keepingScopes.contains(manifest.scope)
            && manifest.outbox.isEmpty
            && isProvisionalCleanLocked(in: folder, committed: committed)
    }

    /// The scopes of replicas holding unsent edits (an outbox or uncommitted provisional text),
    /// or nil when the store's folder cannot be listed or a folder cannot be read: whose work it
    /// holds is then unknown.
    func unsentScopes() -> [ReplicaScope]? {
        Self.io.withLock { _ in
            var scopes: [ReplicaScope] = []
            guard let folders = listedReplicaFolders() else { return nil }
            for entry in folders {
                switch read(folder: entry) {
                case .uncommitted: continue
                case .unreadable: return nil
                case .manifest(let manifest):
                    if !isCleanLocked(manifest: manifest, in: entry, keepingDocumentIDs: []) {
                        scopes.append(manifest.scope)
                    }
                }
            }
            return scopes
        }
    }

    /// Removes only clean, valid replicas for the leaving account/origin that have
    /// no unsent outbox, no uncommitted provisional recovery text, and no protected
    /// document ids (`keepingDocumentIDs`). Dirty, provisional, conflicted, or
    /// unreadable replicas stay untouched with backup enabled.
    @MainActor
    @discardableResult
    public func purgeCleanReplicas(serverOrigin: String, ownerUserID: UUID, keepingDocumentIDs: Set<UUID>)
        -> [ReplicaScope]
    {
        Self.io.withLock { _ in
            removeTombstones()
            var removed: [ReplicaScope] = []
            for entry in replicaFolders() {
                switch read(folder: entry) {
                case .uncommitted:
                    continue
                case .unreadable:
                    setBackupExcluded(false, on: entry)
                case .manifest(let manifest):
                    guard manifest.scope.serverOrigin == serverOrigin,
                        manifest.scope.ownerUserID == ownerUserID
                    else { continue }
                    guard isCleanLocked(manifest: manifest, in: entry, keepingDocumentIDs: keepingDocumentIDs) else {
                        setBackupExcluded(false, on: entry)
                        continue
                    }
                    if (try? removeLocked(for: manifest.scope)) != nil {
                        removed.append(manifest.scope)
                    }
                }
            }
            return removed
        }
    }

    /// Removes `scope`'s replica and its owner marker only while it is clean, as
    /// `purgeCleanReplicas` judges it. Returns whether it was removed.
    @MainActor
    public func removeIfClean(
        for scope: ReplicaScope, keepingDocumentIDs: Set<UUID>, keepingScopes: Set<ReplicaScope>
    ) -> Bool {
        Self.io.withLock { _ in
            guard isCleanLocked(scope, keepingDocumentIDs: keepingDocumentIDs, keepingScopes: keepingScopes)
            else { return false }
            return (try? removeLocked(for: scope)) != nil
        }
    }

    /// Whether `removeIfClean` would remove `scope`'s replica now (an unreadable manifest or
    /// `provisional.json` is not clean).
    @MainActor
    public func isClean(_ scope: ReplicaScope, keepingDocumentIDs: Set<UUID>, keepingScopes: Set<ReplicaScope>) -> Bool
    {
        Self.io.withLock { _ in
            isCleanLocked(scope, keepingDocumentIDs: keepingDocumentIDs, keepingScopes: keepingScopes)
        }
    }

    private func isCleanLocked(
        _ scope: ReplicaScope, keepingDocumentIDs: Set<UUID>, keepingScopes: Set<ReplicaScope>
    ) -> Bool {
        guard let entry = try? folder(for: scope), case .manifest(let manifest) = read(folder: entry) else {
            return false
        }
        return isCleanLocked(
            manifest: manifest, in: entry, keepingDocumentIDs: keepingDocumentIDs, keepingScopes: keepingScopes)
    }

    /// Evicts least-recently-opened clean replicas until total bytes on disk are at
    /// or below `byteLimit` (or no evictable clean replicas remain). Unreadable,
    /// dirty, provisional, protected (`keepingDocumentIDs`), or open (`keepingScopes`)
    /// replicas are never evicted. Returns the scopes that were removed.
    @MainActor
    @discardableResult
    public func evictCleanReplicas(
        overByteLimit byteLimit: Int,
        keepingDocumentIDs: Set<UUID>,
        keepingScopes: Set<ReplicaScope>,
        lastOpened: [String: Date]
    ) -> [ReplicaScope] {
        Self.io.withLock { _ in
            removeTombstones()
            // Sizes first: the common case (under the cap) reads no manifest.
            let folders = replicaFolders().map { (folder: $0, bytes: folderByteCountLocked($0)) }
            var totalBytes = folders.reduce(0) { $0 + $1.bytes }
            guard totalBytes > byteLimit else { return [] }
            var candidates: [(scope: ReplicaScope, bytes: Int, openedAt: Date, name: String)] = []
            for (entry, bytes) in folders {
                switch read(folder: entry) {
                case .uncommitted:
                    continue
                case .unreadable:
                    setBackupExcluded(false, on: entry)
                case .manifest(let manifest):
                    guard
                        isCleanLocked(
                            manifest: manifest, in: entry, keepingDocumentIDs: keepingDocumentIDs,
                            keepingScopes: keepingScopes)
                    else {
                        continue
                    }
                    let name = entry.lastPathComponent
                    let openedAt = lastOpened[name] ?? .distantPast
                    candidates.append((manifest.scope, bytes, openedAt, name))
                }
            }
            candidates.sort { lhs, rhs in
                if lhs.openedAt != rhs.openedAt { return lhs.openedAt < rhs.openedAt }
                return lhs.name < rhs.name
            }
            var evicted: [ReplicaScope] = []
            for candidate in candidates {
                guard totalBytes > byteLimit else { break }
                if (try? removeLocked(for: candidate.scope)) != nil {
                    totalBytes -= candidate.bytes
                    evicted.append(candidate.scope)
                }
            }
            return evicted
        }
    }

    /// A successful return is the durability boundary. The caller must not
    /// publish or send an edit before this returns, and must stop writing after
    /// any failure (the in-memory Yjs transaction itself has no rollback).
    @discardableResult
    public func append(
        _ update: Data, for scope: ReplicaScope, commandID: UUID, baseRevision: UInt64,
        origin: ReplicaJournalEntry.Origin
    ) throws -> ReplicaManifest {
        try Self.io.withLock { _ in
            try appendLocked(update, for: scope, commandID: commandID, baseRevision: baseRevision, origin: origin)
        }
    }

    private func appendLocked(
        _ update: Data, for scope: ReplicaScope, commandID: UUID, baseRevision: UInt64,
        origin: ReplicaJournalEntry.Origin
    ) throws -> ReplicaManifest {
        var manifest = try requireManifest(for: scope)
        if let prior = manifest.journal.first(where: { $0.commandID == commandID }) {
            guard prior.sequence > 0, prior.sequence - 1 == baseRevision, prior.origin == origin,
                try readPayload(prior.file, for: scope) == update
            else { throw ReplicaStoreError.reusedCommand }
            return manifest
        }
        guard manifest.revision == baseRevision, baseRevision < UInt64.max else {
            throw ReplicaStoreError.staleRevision
        }
        let folder = try folder(for: scope)
        if origin == .local { setBackupExcluded(false, on: folder) }
        let file = try writePayload(update, in: folder, journal: true, operation: .append)
        manifest.revision += 1
        manifest.journal.append(
            ReplicaJournalEntry(sequence: manifest.revision, commandID: commandID, origin: origin, file: file))
        if origin == .local { manifest.outbox.append(manifest.revision) }
        try switchManifest(manifest, in: folder, operation: .append)
        return manifest
    }

    /// Verify every referenced file, including old outbox segments covered by
    /// the checkpoint. Corrupt data never becomes a partial successful restore.
    public func restore(for scope: ReplicaScope) throws -> ReplicaRestore? {
        try Self.io.withLock { _ in try restoreLocked(for: scope) }
    }

    private func restoreLocked(for scope: ReplicaScope) throws -> ReplicaRestore? {
        guard let manifest = try readManifest(for: scope) else { return nil }
        let token = NativeEditorDiagnosticsStore.shared.beginInterval(.diskRestore)
        var totalBytes = 0
        var segmentCount = 0
        defer {
            NativeEditorDiagnosticsStore.shared.endInterval(
                .diskRestore, token: token, byteCount: totalBytes, itemCount: segmentCount)
        }
        let checkpoint = try readPayload(manifest.checkpoint, for: scope)
        totalBytes += checkpoint.count
        segmentCount += 1
        var updates: [Data] = []
        for entry in manifest.journal {
            let bytes = try readPayload(entry.file, for: scope)
            totalBytes += bytes.count
            segmentCount += 1
            if entry.sequence > manifest.checkpointSequence { updates.append(bytes) }
        }
        return ReplicaRestore(manifest: manifest, checkpoint: checkpoint, updates: updates)
    }

    /// Provisional (UIKit marked) text, kept in `provisional.json` beside the
    /// manifest and outside it: never journaled, never in the outbox, never
    /// replayed into Yjs. An entry whose command id reached the journal was
    /// committed before a crash skipped its cleanup: it is purged from the
    /// file here, and by `compact` before the journal entry can disappear,
    /// so committed text never comes back as a recovery offer.
    public func provisionalRecoveries(for scope: ReplicaScope) -> [ProvisionalRecovery] {
        Self.io.withLock { _ in
            // shortcut: an unreadable file reads as empty and the next write replaces it; quarantine it if that ever matters.
            guard let manifest = try? readManifest(for: scope) else { return [] }
            let read = readProvisional(manifest)
            // A failed rewrite still returns the live entries: they are the only
            // copy of uncommitted text. The next read or compaction purges again.
            if read.hadCommitted { try? writeProvisional(read.live, for: scope) }
            return read.live
        }
    }

    /// The entries whose command is not journaled, and whether any were.
    private func readProvisional(_ manifest: ReplicaManifest) -> (live: [ProvisionalRecovery], hadCommitted: Bool) {
        guard let file = try? folder(for: manifest.scope).appendingPathComponent("provisional.json"),
            let bytes = try? Data(contentsOf: file),
            let entries = try? JSONDecoder().decode([ProvisionalRecovery].self, from: bytes)
        else { return ([], false) }
        let committed = Set(manifest.journal.map(\.commandID))
        let live = entries.filter { !committed.contains($0.commandID) }
        return (live, live.count != entries.count)
    }

    /// Replaces the provisional entries atomically (flushed temporary file,
    /// rename, directory flush); an empty list removes the file. Requires the
    /// replica folder, so a removed replica cannot regain recovery text.
    public func writeProvisionalRecoveries(_ entries: [ProvisionalRecovery], for scope: ReplicaScope) throws {
        try Self.io.withLock { _ in try writeProvisional(entries, for: scope) }
    }

    private func writeProvisional(_ entries: [ProvisionalRecovery], for scope: ReplicaScope) throws {
        let folder = try folder(for: scope)
        let file = folder.appendingPathComponent("provisional.json")
        if entries.isEmpty {
            if fileManager.fileExists(atPath: file.path) {
                try fileManager.removeItem(at: file)
                try syncDirectory(folder)
            }
            if let manifest = try? readManifest(for: scope) {
                setBackupExcluded(canExcludeFromBackupLocked(manifest: manifest, folder: folder), on: folder)
            }
            return
        }
        setBackupExcluded(false, on: folder)
        let temporary = folder.appendingPathComponent("\(UUID().uuidString).pending")
        try writeFlushed(
            JSONEncoder().encode(entries), to: temporary,
            afterWrite: { try self.interrupt?(.provisional, .payloadWritten) })
        try renameFile(temporary, to: file)
        try syncDirectory(folder)
    }

    /// The committed manifest alone, without reading or verifying payloads.
    public func manifest(for scope: ReplicaScope) throws -> ReplicaManifest? {
        try Self.io.withLock { _ in try readManifest(for: scope) }
    }

    public func outbox(for scope: ReplicaScope) throws -> ReplicaOutboxBatch? {
        try Self.io.withLock { _ in
            _ = try restoreLocked(for: scope)
            let manifest = try requireManifest(for: scope)
            guard !manifest.outbox.isEmpty else { return nil }
            let sequences = Set(manifest.outbox)
            let updates = try manifest.journal.filter { sequences.contains($0.sequence) }.map {
                try readPayload($0.file, for: scope)
            }
            return .capture(manifest: manifest, updates: updates)
        }
    }

    /// Call only after the corresponding HTTP body PATCH confirms. Body/title
    /// half-land must acknowledge the body independently of title retry state.
    /// Deletions are acknowledged by sequence, never by state-vector equality.
    func acknowledge(_ batch: ReplicaOutboxBatch) throws {
        try Self.io.withLock { _ in try acknowledgeLocked(batch) }
    }

    private func acknowledgeLocked(_ batch: ReplicaOutboxBatch) throws {
        var manifest = try requireManifest(for: batch.scope)
        guard batch.generation == manifest.generation, !batch.sequences.isEmpty,
            batch.sequences.count == batch.updates.count,
            batch.sequences == batch.sequences.sorted(), Set(batch.sequences).count == batch.sequences.count,
            batch.sequences.allSatisfy({ $0 > 0 && $0 <= manifest.revision })
        else { throw ReplicaStoreError.invalidAcknowledgment }
        let remaining = batch.sequences.filter { $0 > manifest.httpAcknowledgedThrough }
        guard Array(manifest.outbox.prefix(remaining.count)) == remaining else {
            throw ReplicaStoreError.invalidAcknowledgment
        }
        guard !remaining.isEmpty else { return }
        let entries = Dictionary(uniqueKeysWithValues: manifest.journal.map { ($0.sequence, $0) })
        for (sequence, update) in zip(batch.sequences, batch.updates)
        where sequence > manifest.httpAcknowledgedThrough {
            guard let entry = entries[sequence], try readPayload(entry.file, for: batch.scope) == update else {
                throw ReplicaStoreError.invalidAcknowledgment
            }
        }
        manifest.outbox.removeFirst(remaining.count)
        manifest.httpAcknowledgedThrough = remaining.last!
        let scopeFolder = try folder(for: batch.scope)
        try switchManifest(manifest, in: scopeFolder, operation: .acknowledge)
        setBackupExcluded(canExcludeFromBackupLocked(manifest: manifest, folder: scopeFolder), on: scopeFolder)
    }

    /// Snapshot bytes must represent exactly `baseRevision`. This is an
    /// explicit checkpoint operation, never an encoding done per keystroke.
    /// Switch first, then remove only files the new manifest no longer needs.
    public func compact(for scope: ReplicaScope, checkpoint: Data, baseRevision: UInt64) throws {
        try Self.io.withLock { _ in try compactLocked(for: scope, checkpoint: checkpoint, baseRevision: baseRevision) }
    }

    private func compactLocked(for scope: ReplicaScope, checkpoint: Data, baseRevision: UInt64) throws {
        var manifest = try requireManifest(for: scope)
        guard manifest.revision == baseRevision else { throw ReplicaStoreError.staleRevision }
        // Do not replace corrupt recovery data with a new apparently healthy
        // snapshot. This also verifies every outbox segment before pruning.
        _ = try restoreLocked(for: scope)
        // The journal entries about to go are the only proof that provisional
        // entries with their command ids were committed.
        let provisional = readProvisional(manifest)
        if provisional.hadCommitted { try writeProvisional(provisional.live, for: scope) }
        let folder = try folder(for: scope)
        let previous = [manifest.checkpoint] + manifest.journal.map(\.file)
        let file = try writePayload(checkpoint, in: folder, journal: false, operation: .compact)
        manifest.checkpoint = file
        manifest.checkpointSequence = manifest.revision
        let outbox = Set(manifest.outbox)
        manifest.journal.removeAll { !outbox.contains($0.sequence) }
        try switchManifest(manifest, in: folder, operation: .compact)
        let retained = Set([file.name] + manifest.journal.map { $0.file.name })
        for obsolete in previous where !retained.contains(obsolete.name) {
            try fileManager.removeItem(at: payloadURL(obsolete, in: folder))
        }
        try syncDirectory(folder)
        if fileManager.fileExists(atPath: folder.appendingPathComponent("Journal").path) {
            try syncDirectory(folder.appendingPathComponent("Journal"))
        }
        try interrupt?(.compact, .obsoleteFilesRemoved)
    }

    /// Explicitly discard a replica. The whole folder is renamed to a tombstone
    /// before anything is deleted, so an interruption leaves either the intact
    /// replica or an unreachable tombstone — never a half-deleted replica that
    /// could be mistaken for a valid one. The owner marker is cleared only
    /// after the replica is unreachable; a crash before that leaves the
    /// document read-only rather than classic-editable.
    ///
    /// Quarantined replicas are removed too: the user asked to discard this
    /// work, and a sticky corruption hold must not make it undeletable. The
    /// recovery copies go with the folder.
    @MainActor
    public func remove(for scope: ReplicaScope) throws {
        try Self.io.withLock { _ in try removeLocked(for: scope) }
    }

    @MainActor
    private func removeLocked(for scope: ReplicaScope) throws {
        let folder = try folder(for: scope)
        removeTombstones()
        guard fileManager.fileExists(atPath: folder.path) else {
            _ = ownershipStore?.clear(scope)
            return
        }
        let tombstone = directory.appendingPathComponent("\(UUID().uuidString).removed", isDirectory: true)
        try renameFile(folder, to: tombstone)
        try syncDirectory(directory)
        try interrupt?(.remove, .replicaRenamed)
        _ = ownershipStore?.clear(scope)
        try interrupt?(.remove, .ownershipCleared)
        try? fileManager.removeItem(at: tombstone)
        try? syncDirectory(directory)
    }

    private func removeTombstones() {
        guard let entries = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return }
        for entry in entries where entry.pathExtension == "removed" {
            try? fileManager.removeItem(at: entry)
        }
    }

    private func folder(for scope: ReplicaScope) throws -> URL {
        guard scope.isValid else { throw ReplicaStoreError.invalidScope }
        return directory.appendingPathComponent(try scope.directoryName(), isDirectory: true)
    }

    private func requireManifest(for scope: ReplicaScope) throws -> ReplicaManifest {
        guard let manifest = try readManifest(for: scope) else { throw ReplicaStoreError.missingReplica }
        return manifest
    }

    private func readManifest(for scope: ReplicaScope) throws -> ReplicaManifest? {
        let folder = try folder(for: scope)
        guard !fileManager.fileExists(atPath: folder.appendingPathComponent("Recovery/blocked").path) else {
            throw ReplicaStoreError.quarantined
        }
        let file = folder.appendingPathComponent("manifest.json")
        guard fileManager.fileExists(atPath: file.path) else { return nil }
        let bytes = try Data(contentsOf: file)
        do {
            let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
            guard replicaDigest(envelope.manifest) == envelope.digest else { throw ReplicaStoreError.corrupt }
            let manifest = try JSONDecoder().decode(ReplicaManifest.self, from: envelope.manifest)
            guard manifest.formatVersion == ReplicaManifest.currentFormat else {
                throw ReplicaStoreError.unsupportedFormat
            }
            guard manifest.scope == scope, isValid(manifest) else { throw ReplicaStoreError.corrupt }
            return manifest
        } catch ReplicaStoreError.unsupportedFormat {
            // An older app cannot repair a newer format. Preserve it in place.
            throw ReplicaStoreError.unsupportedFormat
        } catch {
            try quarantine(in: folder, damaged: file)
            throw ReplicaStoreError.corrupt
        }
    }

    private func isValid(_ manifest: ReplicaManifest) -> Bool {
        guard manifest.checkpointSequence <= manifest.revision,
            manifest.httpAcknowledgedThrough <= manifest.revision,
            manifest.journal.map(\.sequence) == manifest.journal.map(\.sequence).sorted(),
            Set(manifest.journal.map(\.sequence)).count == manifest.journal.count,
            Set(manifest.journal.map(\.commandID)).count == manifest.journal.count,
            Set(manifest.journal.map { $0.file.name }).count == manifest.journal.count,
            !manifest.journal.contains(where: { $0.file.name == manifest.checkpoint.name }),
            manifest.journal.allSatisfy({ $0.sequence > 0 && $0.sequence <= manifest.revision }),
            manifest.outbox
                == manifest.journal.filter({
                    $0.origin == .local && $0.sequence > manifest.httpAcknowledgedThrough
                }).map(\.sequence)
        else { return false }
        let replay = manifest.journal.filter { $0.sequence > manifest.checkpointSequence }
        guard UInt64(replay.count) == manifest.revision - manifest.checkpointSequence else { return false }
        return replay.enumerated().allSatisfy { offset, entry in
            entry.sequence == manifest.checkpointSequence + UInt64(offset) + 1
        }
    }

    private func payloadURL(_ file: ReplicaFile, in folder: URL) throws -> URL {
        let pieces = file.name.split(separator: "/", omittingEmptySubsequences: false)
        let leaf: Substring
        if pieces.count == 2, pieces[0] == "Journal" {
            leaf = pieces[1]
        } else if pieces.count == 1 {
            leaf = pieces[0]
        } else {
            throw ReplicaStoreError.corrupt
        }
        guard leaf.hasSuffix(".bin"), UUID(uuidString: String(leaf.dropLast(4))) != nil,
            file.byteCount >= 0
        else { throw ReplicaStoreError.corrupt }
        return folder.appendingPathComponent(file.name)
    }

    private func readPayload(_ file: ReplicaFile, for scope: ReplicaScope) throws -> Data {
        let folder = try folder(for: scope)
        let url: URL
        do { url = try payloadURL(file, in: folder) } catch {
            try quarantine(in: folder, damaged: nil)
            throw ReplicaStoreError.corrupt
        }
        // Permission/I/O errors also stop replay. The originals stay in place
        // if they cannot be copied, so an unavailable disk never means empty.
        do {
            let bytes = try Data(contentsOf: url)
            guard bytes.count == file.byteCount, replicaDigest(bytes) == file.digest else {
                throw ReplicaStoreError.corrupt
            }
            return bytes
        } catch {
            try quarantine(in: folder, damaged: url)
            throw ReplicaStoreError.corrupt
        }
    }

    private func writePayload(_ bytes: Data, in folder: URL, journal: Bool, operation: Operation) throws -> ReplicaFile
    {
        let subfolder = journal ? folder.appendingPathComponent("Journal", isDirectory: true) : folder
        try ensureDirectory(subfolder)
        let name = "\(UUID().uuidString.lowercased()).bin"
        try writeFlushed(
            bytes, to: subfolder.appendingPathComponent(name),
            afterWrite: { try self.interrupt?(operation, .payloadWritten) },
            afterFlush: { try self.interrupt?(operation, .payloadFlushed) })
        try syncDirectory(subfolder)
        try interrupt?(operation, .payloadDirectoryFlushed)
        return ReplicaFile(
            name: journal ? "Journal/\(name)" : name, byteCount: bytes.count, digest: replicaDigest(bytes))
    }

    private func switchManifest(_ manifest: ReplicaManifest, in folder: URL, operation: Operation) throws {
        let bytes = try JSONEncoder().encode(manifest)
        let envelope = try JSONEncoder().encode(Envelope(manifest: bytes, digest: replicaDigest(bytes)))
        let temporary = folder.appendingPathComponent("\(UUID().uuidString).pending")
        try writeFlushed(
            envelope, to: temporary,
            afterWrite: { try self.interrupt?(operation, .manifestWritten) },
            afterFlush: { try self.interrupt?(operation, .manifestFlushed) })
        try renameFile(temporary, to: folder.appendingPathComponent("manifest.json"))
        try interrupt?(operation, .manifestSwitched)
        try syncDirectory(folder)
        try interrupt?(operation, .manifestDirectoryFlushed)
    }

    /// Copy rather than move: interruption during quarantine cannot remove the
    /// only remaining manifest or segment. The durable marker makes the hold
    /// sticky. Recovery is explicit future work; never automatically clear it.
    private func quarantine(in folder: URL, damaged: URL?) throws {
        setBackupExcluded(false, on: folder)
        let recovery = folder.appendingPathComponent("Recovery", isDirectory: true)
        try ensureDirectory(recovery)
        for source in [folder.appendingPathComponent("manifest.json"), damaged].compactMap({ $0 }) {
            guard fileManager.fileExists(atPath: source.path) else { continue }
            let destination = recovery.appendingPathComponent("\(UUID().uuidString).quarantine")
            try writeFlushed(Data(contentsOf: source), to: destination)
        }
        try syncDirectory(recovery)
        let marker = recovery.appendingPathComponent("blocked")
        if !fileManager.fileExists(atPath: marker.path) { try writeFlushed(Data([1]), to: marker) }
        try syncDirectory(recovery)
    }

    private func ensureDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else { throw CocoaError(.fileWriteFileExists) }
            return
        }
        let parent = url.deletingLastPathComponent()
        try ensureDirectory(parent)
        try fileManager.createDirectory(at: url, withIntermediateDirectories: false)
        try syncDirectory(parent)
    }

    private func writeFlushed(
        _ bytes: Data, to url: URL, afterWrite: () throws -> Void = {}, afterFlush: () throws -> Void = {}
    ) throws {
        guard fileManager.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: bytes)
        try afterWrite()
        try handle.synchronize()
        try afterFlush()
    }

    private func renameFile(_ source: URL, to destination: URL) throws {
        guard Darwin.rename(source.path, destination.path) == 0 else { throw posixError() }
    }

    private func syncDirectory(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY)
        guard descriptor >= 0 else { throw posixError() }
        defer { Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else { throw posixError() }
    }

    private func setBackupExcluded(_ excluded: Bool, on folder: URL) {
        var target = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = excluded
        try? target.setResourceValues(values)
    }

    private func isProvisionalCleanLocked(in folder: URL, committed: Set<UUID>) -> Bool {
        let file = folder.appendingPathComponent("provisional.json")
        guard fileManager.fileExists(atPath: file.path) else { return true }
        guard let bytes = try? Data(contentsOf: file),
            let entries = try? JSONDecoder().decode([ProvisionalRecovery].self, from: bytes)
        else { return false }
        return entries.allSatisfy { committed.contains($0.commandID) }
    }

    private func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}

/// One IME composition's provisional text, persisted for explicit recovery
/// (insert at the caret, copy or discard). `.composing` is a live composition,
/// or an interrupted one after a relaunch; `.orphaned` is a commit whose
/// target was deleted or replaced. Never written to Yjs automatically.
public struct ProvisionalRecovery: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable { case composing, orphaned }
    public let commandID: UUID
    public let blockID: String
    public var text: String
    public var state: State

    public init(commandID: UUID, blockID: String, text: String, state: State) {
        self.commandID = commandID
        self.blockID = blockID
        self.text = text
        self.state = state
    }
}
