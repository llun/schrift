import SwiftUI

// The fixture is built with the core's internal markdown-to-Yjs helper; the host only builds in Debug (testable).
@testable import SchriftCore

@main
struct ChecklistTestHostApp: App {
    @State private var model: EditorViewModel
    @State private var loc: LocalizationStore

    init() {
        let suite = "SchriftChecklistTestHost"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        // The fixture is offline: the replica is the only source, so no request leaves the host.
        defaults.set(true, forKey: "schrift.workOffline")
        // Editing belongs to a known account: with none, pages are read-only.
        let owner = UUID(uuidString: "0D0D0D0D-0D0D-4D0D-8D0D-0D0D0D0D0D0D")!
        SignedInUserStore(userDefaults: defaults).remember(owner)
        let localization = LocalizationStore(userDefaults: defaults)
        localization.language = .english
        _loc = State(initialValue: localization)
        let client = DocsAPIClient(baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, cookieProvider: { [] })
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
        let content = DocumentContentCacheStore(directory: directory)
        let children = DocumentChildrenCacheStore(userDefaults: defaults, serverOrigin: client.serverOrigin)
        let replicaStore = ReplicaStore(
            directory: directory.appendingPathComponent("ReplicaDrafts"),
            ownershipStore: ReplicaOwnershipStore(userDefaults: defaults))
        let documentID = UUID()
        let scope = ReplicaScope(
            serverOrigin: "https://docs.example.org", ownerUserID: owner, org: "docs", documentID: documentID)
        // The fixture's page is a native replica, so the editor restores it offline and stays writable.
        _ = try? replicaStore.create(
            for: scope,
            checkpoint: BlockNoteYjs.encode(
                MarkdownYjs.blockNoteBlocks(from: Self.markdown, serverOrigin: "https://docs.example.org"), clientID: 1)
        )
        let coordinator = DocumentSaveCoordinator(
            client: client,
            draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: replicaStore, contentCache: content,
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            attachmentStore: PendingAttachmentStore(userDefaults: defaults, directory: directory),
            listCache: DocumentCacheStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            childrenCache: children,
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop)
        let vm = EditorViewModel(
            client: client, documentID: documentID, title: "Checklist",
            saveCoordinator: coordinator, signedInUser: SignedInUserStore(userDefaults: defaults),
            contentCache: content, childrenCache: children,
            availability: OnlineAvailability(userDefaults: defaults))
        _model = State(initialValue: vm)
    }

    /// `--checklist-filter` seeds the mixed document the filter tests read; the default
    /// branch seeds the six dense rows `ChecklistHitTests` taps.
    private static var markdown: String {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--checklist-filter") else {
            return (1...6).map { "- [ ] Task \($0)" }.joined(separator: "\n")
        }
        if arguments.contains("--all-completed") {
            return "- [x] Finished one\n- [x] Finished two"
        }
        return """
            Introduction

            - [x] Finished one
            - [ ] Next task
            - [x] Finished two

            1. First numbered
            2. Second numbered

            Tail paragraph
            """
    }

    private static func pinRow(documentID: UUID) -> Document {
        var abilities = DocumentAbilities()
        abilities.update = true
        return Document(
            id: documentID, title: "Checklist", excerpt: nil, abilities: abilities,
            linkReach: .restricted, linkRole: .editor, isFavorite: false, depth: 1, numchild: 0, path: "0001",
            createdAt: Date(), updatedAt: Date(), userRole: nil, creator: nil)
    }

    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--offline-controls") {
                OfflineControlsTestHost()
            } else if ProcessInfo.processInfo.arguments.contains("--reading-controls-audit") {
                ChecklistReadingControlsAuditHost(
                    initiallyHidingCompleted: ProcessInfo.processInfo.arguments.contains("--audit-hidden-completed")
                )
                .environment(loc)
            } else {
                NavigationStack {
                    EditorView(
                        viewModel: model, reach: .restricted,
                        serverHost: "docs.example.org", serverOrigin: "https://docs.example.org",
                        pinRow: Self.pinRow(documentID: model.documentID), isOffline: true
                    )
                }
                .environment(loc)
                .environment(DocumentCollaborationManager.inert())
                .environment(AttachmentLoader.inert())
                .environment(ImageLoader.inert())
                .preferredColorScheme(.light)
                .environment(
                    \.dynamicTypeSize,
                    ProcessInfo.processInfo.arguments.contains("--accessibility") ? .accessibility3 : .large
                )
            }
        }
    }
}

/// Isolates the new production chrome for an unfiltered accessibility audit.
/// Whole-editor flow/scroll tests still use the complete production screen.
private struct ChecklistReadingControlsAuditHost: View {
    @State private var hidden: Bool

    init(initiallyHidingCompleted: Bool) {
        _hidden = State(initialValue: initiallyHidingCompleted)
    }

    var body: some View {
        VStack {
            ChecklistReadingControls(hidesCompleted: $hidden, hiddenCount: hidden ? 2 : 0)
            Spacer()
        }
        .padding()
        .background(DocsColor.surfacePage)
    }
}
