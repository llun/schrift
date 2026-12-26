import CryptoKit
import Foundation

/// Unsynced replicas belong to an account, not just to a document UUID. The
/// directory name is a digest so neither document content nor account names
/// appear in paths. Callers must supply the authenticated account's full scope.
public struct ReplicaScope: Codable, Hashable, Sendable {
    public let serverOrigin: String
    public let ownerUserID: UUID
    public let org: String
    public let documentID: UUID

    public var isValid: Bool {
        guard let url = URLComponents(string: serverOrigin),
            url.scheme == "https" || url.scheme == "http", url.host?.isEmpty == false,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
            url.path.isEmpty || url.path == "/", !org.isEmpty
        else { return false }
        return true
    }

    public func directoryName() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return replicaDigest(try encoder.encode(self))
    }

    public init(serverOrigin: String, ownerUserID: UUID, org: String, documentID: UUID) {
        self.serverOrigin = serverOrigin
        self.ownerUserID = ownerUserID
        self.org = org
        self.documentID = documentID
    }
}

public struct ReplicaFile: Codable, Equatable, Sendable {
    public let name: String
    public let byteCount: Int
    let digest: String
}

public struct ReplicaJournalEntry: Codable, Equatable, Sendable {
    public enum Origin: String, Codable, Sendable { case local, remote }
    let sequence: UInt64
    let commandID: UUID
    let origin: Origin
    let file: ReplicaFile
}

/// Only this small, atomically switched value determines which immutable files
/// are committed. Outbox entries may precede the checkpoint after compaction:
/// they still have to be sent even though replay no longer needs them.
public struct ReplicaManifest: Codable, Equatable, Sendable {
    public static let currentFormat = 1
    public let formatVersion: Int
    public let scope: ReplicaScope
    let generation: UUID
    public var revision: UInt64
    var checkpointSequence: UInt64
    public var checkpoint: ReplicaFile
    public var journal: [ReplicaJournalEntry]
    public var outbox: [UInt64]
    var httpAcknowledgedThrough: UInt64
    let projectionCacheVersion: Int
    /// Optional-on-decode marker identifying the local-create `documentID` that migrated onto
    /// this server replica, so migration only trusts an existing destination manifest as an
    /// already-migrated partial completion when it came from that create.
    public var migratedFromLocalID: UUID? = nil
}

public struct ReplicaRestore: Sendable {
    public let manifest: ReplicaManifest
    public let checkpoint: Data
    /// Ordered updates after the checkpoint; applying Yjs updates twice is safe.
    public let updates: [Data]
    /// The unsent batch, from the same verified read; nil when everything is acknowledged.
    var outbox: ReplicaOutboxBatch? = nil
}

/// A captured, durable HTTP batch. Acknowledgment cannot accidentally include a
/// keystroke appended while the request was in flight. A socket send is never
/// sufficient evidence to call `acknowledge`.
public struct ReplicaOutboxBatch: Equatable, Sendable {
    public let scope: ReplicaScope
    let generation: UUID
    let sequences: [UInt64]
    public let updates: [Data]

    fileprivate init(scope: ReplicaScope, generation: UUID, sequences: [UInt64], updates: [Data]) {
        self.scope = scope
        self.generation = generation
        self.sequences = sequences
        self.updates = updates
    }

    static func capture(manifest: ReplicaManifest, updates: [Data]) -> Self {
        Self(scope: manifest.scope, generation: manifest.generation, sequences: manifest.outbox, updates: updates)
    }

    /// The sequences after `acknowledged`, split into the requests that send them. Each part
    /// can be acknowledged on its own, in order.
    func requests(after acknowledged: UInt64, byteLimit: Int) -> [(part: Self, update: Data)] {
        let sent = sequences.prefix { $0 <= acknowledged }.count
        var start = sent
        return YUpdateBatch.groups(Array(updates.dropFirst(sent)), byteLimit: byteLimit).map { group in
            let range = start..<(start + group.count)
            start = range.upperBound
            let part = Self(
                scope: scope, generation: generation, sequences: Array(sequences[range]),
                updates: Array(updates[range]))
            return (part, group.update)
        }
    }
}

/// Optional-on-decode on PendingDraft. Markdown is a compatibility shadow; raw
/// generation/revision provenance is required in addition to canonical equality.
public struct ReplicaDraftReference: Codable, Equatable, Sendable {
    public let scope: ReplicaScope
    public let formatVersion: Int
    let generation: UUID
    let revision: UInt64
    let projectionDigest: String

    public init(manifest: ReplicaManifest, markdown: String) {
        scope = manifest.scope
        formatVersion = manifest.formatVersion
        generation = manifest.generation
        revision = manifest.revision
        projectionDigest = replicaDigest(Data(canonicalMarkdown(markdown).utf8))
    }

    public func matches(markdown: String) -> Bool {
        projectionDigest == replicaDigest(Data(canonicalMarkdown(markdown).utf8))
    }
}

func replicaDigest(_ bytes: Data) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}
