import Foundation
import Observation

/// The native editor's media uploads (PR13a, queued since PR13b): the
/// classic preparation (`preparedImageData`, `loadPickedAttachmentFile`)
/// feeding the coordinator's durable native queue.
///
/// The block exists before its upload (the slash menu inserts it empty, as the
/// web does); an upload records the block's **slot** (its kind and url) when
/// it starts and is queued at once, online or offline
/// (`DocumentSaveCoordinator.queueNativeAttachment`: bytes and record on disk
/// first). The coordinator uploads, checkpoints the URL and commits
/// `.mediaProps([name, url], expecting: slot)` through a headless lease of the
/// document's replica, so it lands whether this editor is still open or not,
/// and after a relaunch. A block deleted, retyped or filled meanwhile refuses
/// the commit and drops the record. The URL written is always the server's own
/// media URL for **this** document; nothing local, no placeholder and no picked
/// file name the server did not store ever reaches the replica. One upload per
/// block at a time. A local document (no server id) is refused with a notice.
@MainActor @Observable
final class NativeMediaUploads {
    /// Uploads to document `documentID`, answering the absolute media URL (or
    /// nil when the server gave none): `uploadAttachment` then
    /// `readyMediaURLString` (`DocsAPIClient.mediaUploader`).
    typealias Upload =
        @Sendable (
            _ documentID: UUID, _ fileName: String, _ contentType: String, _ data: Data,
            _ onProgress: (@Sendable (Double) -> Void)?
        ) async throws -> String?

    enum Source: Sendable {
        /// A photo's original bytes; re-encoded without metadata, as PNG when
        /// transparent (and under 8 MB) and JPEG otherwise.
        case photo(@Sendable () async throws -> Data?)
        /// A picked file, sized and named by `loadPickedAttachmentFile`.
        case file(@Sendable () async throws -> PreparedAttachmentFile?)
    }

    /// Blocks whose bytes are being prepared, before they are queued.
    private(set) var preparing: Set<String> = []
    /// Serializes off-main byte preparation so multi-item batches only keep one
    /// decoded image or file buffer in memory at a time.
    @ObservationIgnored private var preparationTail: Task<Void, Never>?
    /// The last failure, for the block it was for. `argument` fills the key's `%@` (the
    /// server's upload limit), so the notice can name it.
    struct Failure {
        let blockID: String
        let key: L10nKey
        let argument: String?

        @MainActor
        func text(_ loc: LocalizationStore) -> String {
            argument.map { loc.format(key, $0) } ?? loc[key]
        }
    }

    private(set) var failure: Failure?
    /// The document's replica scope (its server id and account); nil for a
    /// document only this device knows, which cannot upload. Every record
    /// shown, retried or discarded is this account's (review X5).
    let scope: ReplicaScope?
    var documentID: UUID? { scope?.documentID }
    @ObservationIgnored private let queue: DocumentSaveCoordinator

    init(scope: ReplicaScope?, queue: DocumentSaveCoordinator) {
        self.scope = scope
        self.queue = queue
    }

    /// Block `blockID`'s queued upload (waiting, uploading or failed), if any.
    func record(_ blockID: String) -> PendingAttachment? {
        scope.flatMap { queue.nativeAttachment(scope: $0, blockID: blockID) }
    }

    /// What an upload of this document is doing, by block: under way, waiting for a later pass
    /// (offline, or nothing may write the document yet: review Y3), or failed.
    enum State { case uploading, waiting, failed }

    var uploadingBlocks: Set<String> { blocks(.uploading).union(preparing) }
    var waitingBlocks: Set<String> { blocks(.waiting) }
    var failedBlocks: Set<String> { blocks(.failed) }

    func state(of record: PendingAttachment) -> State {
        if record.failedAt != nil { return .failed }
        return queue.nativeWaiting.contains(record.localID) ? .waiting : .uploading
    }

    /// Determinate upload fraction (0...1) for `blockID` while bytes are being sent, nil otherwise.
    func uploadProgress(for blockID: String) -> Double? {
        guard let record = record(blockID), state(of: record) == .uploading else { return nil }
        return queue.nativeUploadProgress[record.localID]
    }

    /// Active upload fractions keyed by block id for this document's account and scope.
    var uploadProgress: [String: Double] {
        guard let scope else { return [:] }
        _ = queue.pendingAttachmentsVersion
        // Read unconditionally before the early exit so `withObservationTracking` observes the first byte sent.
        let progress = queue.nativeUploadProgress
        guard !progress.isEmpty else { return [:] }
        var result: [String: Double] = [:]
        for record in queue.nativeAttachments(scope: scope) {
            guard state(of: record) == .uploading, let blockID = record.native?.blockID,
                let fraction = progress[record.localID]
            else { continue }
            result[blockID] = fraction
        }
        return result
    }

    private func blocks(_ wanted: State) -> Set<String> {
        guard let scope else { return [] }
        _ = queue.pendingAttachmentsVersion
        return Set(
            queue.nativeAttachments(scope: scope).filter { state(of: $0) == wanted }.compactMap(\.native?.blockID))
    }

    /// Block `blockID`'s queued bytes as a file named for their type, so its
    /// card plays or previews what is uploading; nil without a queued upload.
    func localFile(_ blockID: String) -> URL? {
        guard let record = record(blockID), let target = record.native,
            let data = queue.pendingAttachmentData(localID: record.localID)
        else { return nil }
        return NativeMediaPresenter.stage(data, fileExtension: (target.fileName as NSString).pathExtension)
    }

    /// Whether `blockID` is currently preparing its upload bytes before queueing.
    func isPreparing(_ blockID: String) -> Bool { preparing.contains(blockID) }

    /// Whether the coordinator currently backs a server document that can accept uploads.
    var canStartAnyUpload: Bool { documentID != nil }

    /// Whether an upload into `blockID` can start now (a server document, none under way for it).
    func canUpload(_ blockID: String) -> Bool {
        documentID != nil && !preparing.contains(blockID) && record(blockID) == nil
    }

    /// Called on every edit: a needless write would update every view that shows the notice.
    func clearFailure() {
        guard failure != nil else { return }
        failure = nil
    }

    /// A failed upload goes again (its bytes are still queued).
    func retry(_ blockID: String) {
        guard let record = record(blockID) else { return }
        queue.retryPendingAttachment(localID: record.localID)
    }

    /// The queued upload and its bytes go; the block stays as it is.
    func discard(_ blockID: String) {
        guard let record = record(blockID) else { return }
        queue.discardPendingAttachment(localID: record.localID)
    }

    /// Prepares `source` and queues it for media block `blockID` of
    /// `session`'s surface (the document's, or a column's), whose slot is
    /// `slot` now. Nil (and a failure notice) when it cannot start.
    @discardableResult
    func start(
        _ source: Source,
        into blockID: String,
        slot: MediaBlock.Slot,
        in session: NativeEditorSession,
        onCleanup: (@Sendable () -> Void)? = nil
    ) -> Task<Void, Never>? {
        failure = nil
        guard let scope, session.scope == scope else {
            onCleanup?()
            fail(blockID, .native_editor_media_upload_offline)
            return nil
        }
        guard canUpload(blockID) else {
            onCleanup?()
            return nil
        }
        preparing.insert(blockID)
        // Never retained across the preparation: a closed editor is gone, not kept alive.
        let target = WeakSession(session: session)
        let previous = preparationTail
        let task = Task { [weak self] in
            defer { onCleanup?() }
            await previous?.value
            await self?.prepare(source, into: blockID, slot: slot, scope: scope, target: target)
        }
        preparationTail = task
        return task
    }

    private func prepare(
        _ source: Source, into blockID: String, slot: MediaBlock.Slot, scope: ReplicaScope, target: WeakSession
    ) async {
        defer { preparing.remove(blockID) }
        guard !Task.isCancelled else { return }
        let fileName: String
        let contentType: String
        let data: Data
        do {
            switch source {
            case .photo(let load):
                guard let original = try await load() else { return }
                // Off the main actor: decoding a 48 MP HEIC must not freeze the editor.
                guard
                    let prepared = await Task.detached(
                        priority: .userInitiated, operation: { preparedImageData(from: original) }
                    ).value
                else { return fail(blockID, .native_editor_media_upload_failed) }
                (fileName, contentType, data) = (
                    "photo." + prepared.fileExtension, prepared.contentType, prepared.data
                )
            case .file(let load):
                guard let file = try await load() else { return }
                if slot.node == "image" || isNonSVGRasterImageData(file.data) {
                    // Any raster image (even under-claimed as a generic `.file`) is
                    // re-encoded without metadata so EXIF/GPS never leaves the device.
                    guard
                        let prepared = await Task.detached(
                            priority: .userInitiated, operation: { preparedImageData(from: file.data) }
                        ).value
                    else { return fail(blockID, .native_editor_media_upload_failed) }
                    let stem = (file.fileName as NSString).deletingPathExtension
                    (fileName, contentType, data) = (
                        (stem.isEmpty ? "photo" : stem) + "." + prepared.fileExtension,
                        prepared.contentType, prepared.data
                    )
                } else if let fileExtension = videoUploadExtension(
                    fileName: file.fileName, contentType: file.contentType, data: file.data)
                {
                    // A video's location and device details never leave the device, like a photo's.
                    guard
                        let video = await Task.detached(
                            priority: .userInitiated,
                            operation: { await preparedVideoData(from: file.data, fileExtension: fileExtension) }
                        ).value
                    else { return fail(blockID, .native_editor_media_upload_failed) }
                    // Named for the container it was rewritten as: a renamed or extensionless video was
                    // matched by its content type, which already names that container.
                    let stem = (file.fileName as NSString).deletingPathExtension
                    let name =
                        (file.fileName as NSString).pathExtension.lowercased() == fileExtension
                        ? file.fileName : (stem.isEmpty ? "video" : stem) + "." + fileExtension
                    // Written as a 3GP (a 3G2 included), so it is typed as one unless it claims 3GPP.
                    let type =
                        fileExtension == "3gp" && !file.contentType.lowercased().hasSuffix("/3gpp")
                        ? "video/3gpp" : file.contentType
                    (fileName, contentType, data) = (name, type, video)
                } else {
                    (fileName, contentType, data) = (file.fileName, file.contentType, file.data)
                }
            }
        } catch AttachmentImportError.tooLarge {
            return fail(blockID, .editor_error_file_too_large)
        } catch {
            return fail(blockID, .native_editor_media_upload_failed)
        }
        // Preparation awaited: the editor that started this may have closed
        // (Done, a sign-out or another account's reopen). Nothing is queued then.
        guard target.session.map({ !$0.isClosed }) == true else {
            return fail(blockID, .native_editor_media_upload_dropped)
        }
        // The server's own cap, read from its config: a file it will refuse is refused here,
        // before its bytes are queued, with the limit named.
        let limit = queue.nativeUploadByteLimit
        guard data.count <= limit else {
            return fail(
                blockID, .native_editor_media_upload_too_large,
                argument: ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .binary))
        }
        let queued = queue.queueNativeAttachment(
            scope: scope,
            target: NativeMediaTarget(
                org: scope.org, blockID: blockID, slot: slot, fileName: fileName, contentType: contentType),
            data: data)
        if queued == nil { fail(blockID, .native_editor_media_upload_failed) }
    }

    private struct WeakSession {
        weak var session: NativeEditorSession?
    }

    private func fail(_ blockID: String, _ key: L10nKey, argument: String? = nil) {
        failure = Failure(blockID: blockID, key: key, argument: argument)
    }
}

extension DocsAPIClient {
    /// The native editor's upload (PR13a): the classic attachment upload and
    /// its bounded media-check poll, answering the URL to embed.
    /// `isCurrent` binds the upload to the sign-in generation it started in
    /// (`SignInGenerationClock.isCurrent`), checked when the request is built.
    nonisolated func mediaUploader(
        maxAttempts: Int = 5, retryInterval: Duration = .seconds(1), isCurrent: (@Sendable () -> Bool)? = nil
    ) -> NativeMediaUploads.Upload {
        { [self] documentID, fileName, contentType, data, onProgress in
            let path = try await uploadAttachment(
                documentID: documentID, fileName: fileName, contentType: contentType, data: data,
                isCurrent: isCurrent, onProgress: onProgress)
            return await readyMediaURLString(
                fromMediaCheckPath: path, maxAttempts: maxAttempts, retryInterval: retryInterval)
        }
    }
}
