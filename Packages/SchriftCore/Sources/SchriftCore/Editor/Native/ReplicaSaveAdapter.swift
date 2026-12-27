import Foundation

public enum ReplicaSaveError: Error, Equatable {
    case incompatibleDraft, staleReference, invalidScope
    /// `DocumentSaveCoordinator.enqueueReplica`'s own refusals, named so the save-failure alert says
    /// which guard held: another server or account, an unreadable (quarantined) draft store, or a
    /// document still waiting to be created.
    case otherServerOrAccount, quarantinedDrafts, pendingCreate
}

/// An immutable captured save, constructed only after the raw journal is
/// verified. Keeping the adapter here also preserves the injected store's
/// identity across the coordinator's queued/in-flight slots.
public struct ReplicaSaveRequest: Equatable, Sendable {
    public let adapter: ReplicaSaveAdapter
    public let reference: ReplicaDraftReference
    let batch: ReplicaOutboxBatch?
    /// Whether the save sends text, or only a title.
    public var sendsText: Bool { batch != nil }

    fileprivate init(adapter: ReplicaSaveAdapter, reference: ReplicaDraftReference, batch: ReplicaOutboxBatch?) {
        self.adapter = adapter
        self.reference = reference
        self.batch = batch
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.reference == rhs.reference && lhs.batch == rhs.batch
    }
}

/// Docs 6 only. Saves use the coordinator's existing single-writer slots and
/// half-land handling, never the Markdown diff.
@MainActor
public final class ReplicaSaveAdapter {
    /// Compaction runs once this many journal segments are already covered
    /// (acknowledged local or integrated remote). Unsent outbox segments are
    /// retained by compaction, so they never count toward it.
    public nonisolated static let compactionJournalThreshold = 64
    /// Raw update bytes joined into one PATCH: about 2,000 keystrokes, while still small enough
    /// (87 KB as Base64) for a slow connection and a server's default body limit.
    nonisolated static let requestByteLimit = 64 * 1024

    public let scope: ReplicaScope
    private let store: ReplicaStore

    public init(store: ReplicaStore, scope: ReplicaScope) {
        self.store = store
        self.scope = scope
    }

    /// The only per-keystroke work: append the incremental bytes durably.
    /// Projection/shadow generation and HTTP scheduling happen separately.
    /// Callable from any domain: the store's journal is serialized (PR08a).
    public nonisolated func record(_ command: NativeEditCommand, update: Data) throws {
        try store.append(update, for: scope, commandID: command.id, baseRevision: command.baseRevision, origin: .local)
    }

    /// Re-captures a stored draft: `markdown` is that draft's shadow and must
    /// match `expected`. A reference older than the journal (keystrokes appended
    /// after its draft was written) is re-stamped from the current raw revision,
    /// never from its stale Markdown. A different scope, format or generation, a
    /// revision ahead of the journal, or a mismatched shadow is refused.
    public func prepare(
        markdown: String, expected: ReplicaDraftReference
    ) throws -> (request: ReplicaSaveRequest, markdown: String) {
        let restored = try restoreVerified()
        let manifest = restored.manifest
        guard expected.scope == scope, expected.formatVersion == manifest.formatVersion,
            expected.generation == manifest.generation, expected.revision <= manifest.revision,
            expected.matches(markdown: markdown)
        else { throw ReplicaSaveError.staleReference }
        return try capture(
            restored,
            markdown: expected.revision < manifest.revision
                ? Self.projectedMarkdown(restored, interlinkingOrigin: scope.serverOrigin) : markdown)
    }

    /// First capture, with no stored draft: the shadow always comes from raw,
    /// so no caller-supplied Markdown is ever stamped as current.
    public func prepare() throws -> (request: ReplicaSaveRequest, markdown: String) {
        let restored = try restoreVerified()
        return try capture(restored, markdown: Self.projectedMarkdown(restored, interlinkingOrigin: scope.serverOrigin))
    }

    private func restoreVerified() throws -> ReplicaRestore {
        guard scope.isValid, let restored = try store.restore(for: scope) else { throw ReplicaSaveError.invalidScope }
        return restored
    }

    private func capture(
        _ restored: ReplicaRestore, markdown: String
    ) throws -> (request: ReplicaSaveRequest, markdown: String) {
        let reference = ReplicaDraftReference(manifest: restored.manifest, markdown: markdown)
        return (ReplicaSaveRequest(adapter: self, reference: reference, batch: restored.outbox), markdown)
    }

    /// The compatibility shadow of a verified raw revision. Read-only: this
    /// throwaway replica never authors, and the shadow is never a writer.
    /// Best-effort when the document has no total shadow (an opaque/rich
    /// block): the draft's markdown is only a fingerprint/display shadow, so
    /// a capture must never fail for lack of one — the raw bytes are what the
    /// save sends.
    private static func projectedMarkdown(_ restored: ReplicaRestore, interlinkingOrigin: String?) throws -> String {
        let doc = YDoc(clientID: 0)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(restored.checkpoint), origin: .remote)
        for update in restored.updates { try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote) }
        guard doc.store.pendingStructs == nil, doc.store.pendingDs == nil else { throw ReplicaStoreError.corrupt }
        return NativeBlockProjection.lossyMarkdownShadow(doc, interlinkingOrigin: interlinkingOrigin)
    }

    /// The replica without its unsent edits: the body the server holds if nobody else wrote.
    /// A save that failed partway leaves the server there, matching neither the draft nor its
    /// baseline. Nil once a checkpoint folds an unsent edit in; the caller then asks, as for any
    /// server body it cannot explain.
    public func confirmedMarkdown() -> String? {
        guard let restored = try? restoreVerified() else { return nil }
        let manifest = restored.manifest
        guard let firstUnsent = manifest.outbox.first, firstUnsent > manifest.checkpointSequence else { return nil }
        let unsent = Set(manifest.outbox)
        let sequences = manifest.journal.map(\.sequence).filter { $0 > manifest.checkpointSequence }
        let confirmed = zip(sequences, restored.updates).filter { !unsent.contains($0.0) }.map(\.1)
        return try? Self.projectedMarkdown(
            ReplicaRestore(manifest: manifest, checkpoint: restored.checkpoint, updates: confirmed),
            interlinkingOrigin: scope.serverOrigin)
    }

    public func isCurrent(_ request: ReplicaSaveRequest) -> Bool {
        func matches(_ manifest: ReplicaManifest) -> Bool {
            manifest.generation == request.reference.generation
                && manifest.revision == request.reference.revision && manifest.outbox.isEmpty
        }
        // The index alone answers "no"; only a "yes", which clears the draft, reads every file.
        guard let manifest = try? store.manifest(for: scope), matches(manifest),
            let restored = try? store.restore(for: scope)
        else { return false }
        return matches(restored.manifest)
    }

    /// Bounds journal growth: compacts once the covered segments reach the
    /// threshold. Not on every empty outbox, which would re-encode the whole
    /// document on the main actor after every save. The checkpoint is encoded
    /// from the verified raw revision, and compaction keeps the revision and
    /// generation, so outstanding draft references stay valid. Best-effort: a
    /// failed compaction leaves the journal intact and must never fail a save
    /// that already landed.
    @discardableResult
    public func compactIfNeeded() -> Bool {
        do {
            guard let manifest = try store.manifest(for: scope),
                manifest.journal.count - manifest.outbox.count >= Self.compactionJournalThreshold,
                let restored = try store.restore(for: scope)
            else { return false }
            let token = NativeEditorDiagnosticsStore.shared.beginInterval(.checkpointCompact)
            var checkpointSize = 0
            defer {
                NativeEditorDiagnosticsStore.shared.endInterval(
                    .checkpointCompact, token: token, byteCount: checkpointSize, itemCount: manifest.journal.count)
            }
            let checkpoint = try Self.fullState(restored)
            checkpointSize = checkpoint.count
            try store.compact(for: scope, checkpoint: checkpoint, baseRevision: restored.manifest.revision)
            return true
        } catch {
            return false
        }
    }

    /// The journaled edits, joined into as few PATCHes as `requestByteLimit` allows.
    /// Confirmation of each PATCH precedes the durable acknowledgment of the edits it
    /// carried; a failure keeps the rest for the next try. The caller attempts title
    /// after the last. Delete-only bytes are never inferred from a vector.
    public func saveBody(_ request: ReplicaSaveRequest, client: DocsAPIClient) async throws {
        guard client.serverOrigin == scope.serverOrigin, request.reference.scope == scope,
            let restored = try store.restore(for: scope),
            restored.manifest.generation == request.reference.generation,
            restored.manifest.revision >= request.reference.revision
        else { throw ReplicaSaveError.staleReference }
        let config = try await client.serverConfig()
        guard config.usesCollaborationYDocServer, config.collaborationOrg == scope.org else {
            throw ReplicaSaveError.invalidScope
        }
        guard try await client.currentUser().id == scope.ownerUserID else { throw DocsAPIError.forbidden }
        if let batch = request.batch {
            for request in batch.requests(
                after: restored.manifest.httpAcknowledgedThrough, byteLimit: Self.requestByteLimit)
            {
                try await client.applyCollaborationYDocUpdate(
                    documentID: scope.documentID, org: scope.org, update: request.update)
                try store.acknowledge(request.part)
            }
            // Not after a failure partway: a checkpoint would fold the unsent rest in, and
            // `confirmedMarkdown` could no longer tell it from what the server has.
            compactIfNeeded()
        }
    }

    /// The full Yjs state of a verified raw revision. Read-only: this throwaway
    /// replica never authors, and the checkpoint is never a writer.
    public static func fullState(_ restored: ReplicaRestore) throws -> Data {
        let doc = YDoc(clientID: 0)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(restored.checkpoint), origin: .remote)
        for update in restored.updates { try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote) }
        guard doc.store.pendingStructs == nil, doc.store.pendingDs == nil else { throw ReplicaStoreError.corrupt }
        return try YStateEncoder.encodeStateAsUpdate(doc)
    }

    /// Whether a verified replica holds only an empty document (no blocks beyond empty root
    /// paragraphs and canonically empty Markdown shadow). Fails closed (`false`) on corrupt or
    /// unprojectable blocks.
    nonisolated static func isContentEmpty(_ restored: ReplicaRestore, interlinkingOrigin: String) -> Bool {
        let doc = YDoc(clientID: 0)
        defer { doc.destroy() }
        do {
            try doc.applyUpdate(YUpdateDecoder.decode(restored.checkpoint), origin: .remote)
            for update in restored.updates { try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote) }
        } catch {
            return false
        }
        guard doc.store.pendingStructs == nil, doc.store.pendingDs == nil else { return false }
        let blocks = NativeBlockProjection.project(doc, nativeMarks: false, inlineObjects: true).blocks
        guard
            blocks.allSatisfy({
                $0.depth == 0 && $0.block.node == "paragraph" && $0.block.runs.allSatisfy(\.text.isEmpty)
            }),
            let markdown = NativeBlockProjection.markdownShadow(doc, interlinkingOrigin: interlinkingOrigin)
        else {
            return false
        }
        return syncCanonicalMarkdown(markdown).isEmpty
    }
}
