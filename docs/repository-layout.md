# Repository layout

```
Schrift/
├── App/                 app entry (SchriftApp), root navigation (RootView),
│                        the tab shell lives in Features/Home/MainTabView,
│                        AppAppearance + AppearanceStore (dark-mode preference)
├── DesignSystem/
│   ├── Tokens/          DocsColor, DocsTypography (DocsFont/DocsTracking),
│   │                    DocsSpacing, DocsRadius, DocsMotion (Reduce Motion → animation),
│   │                    HexColor (light+dark adaptive),
│   │                    MaterialIcon (the app's icon set — Material Symbols)
│   └── Components/      Avatar, AvatarGroup, Badge, Button, DocIcon, DocIdentity, DocRow, PinnedCard,
│                        IconButton, LinkReachPill (its LinkReach classifier is in
│                        the package's Networking/), ListRow, ListSection,
│                        MaterialSymbol, OfflineBanner, SearchField, SheetHeader,
│                        ShareMemberRow, Skeleton, SwipeRevealRow, Switch, TextField,
│                        Toast (SwiftUI + style resolvers, each with light+dark hex)
│                        — plus SwipeRevealGesture, the one file here that is not a
│                        component: the UIKit gesture bridge SwipeRevealRow drags with
│                        (UIGestureRecognizerRepresentable + pure gates), so it has no
│                        #Preview catalog and no style resolver
├── DesignSystemCatalog/ ComponentCatalogPreview (visual QA catalog)
├── Features/
│   ├── Connect/         server URL entry + WKWebView OIDC login sheets (WebLoginSheet,
│   │                    the Cancel/spinner/error chrome both of them share) + the session-expiry
│   │                    re-login sheet (ReauthenticationSheetView +
│   │                    ReauthenticationViewModel, tried first invisibly by
│   │                    SilentReauthenticationView), RecentServersStore
│   ├── Documents/       DocumentActions — the one delete/pin/move ladder, shared by the
│   │                    Options sheet and every swipe surface — plus the move destination
│   │                    picker (MoveDocumentViewModel + MoveDocumentSheetView)
│   ├── Home/            document list (pinned + recent, each document in exactly one),
│   │                    offline metadata cache, FavoriteOverlay (pins vs. a list fetch that
│   │                    predates them; and the Pinned/Recent split), MoveOverlay (moves vs.
│   │                    the same race)
│   ├── Search/ Shared/  the other tabs; Profile also hosts the Appearance/Language
│   │   Profile/         picker sheets (AppearancePickerSheet, LanguagePickerSheet),
│   │                    the server-version row (ServerConfig), the Attachments
│   │                    list (AttachmentsScreen: every file linked from a document
│   │                    in the content cache, no request of its own — docs has no
│   │                    attachments listing API), and Recently deleted
│   │                    (RecentlyDeletedScreen + RecentlyDeletedViewModel: the
│   │                    server's own trash, restored one page at a time — see
│   │                    Networking for the trashbin and restore routes)
│   ├── Options/ Share/
│   └── Editor/          native editor, save coordinator, drafts, content cache,
│                        file attachments (AttachmentLoader + AttachmentCardView),
│                        Pages tree drawer (PagesTreeDrawer + PagesTreeViewModel,
│                        the whole tree around the open page (documents/{id}/tree/),
│                        lazy per-level children via the children cache; PagesDrawerPan:
│                        the edge pull / drag-to-close, progress-driven, back-swipe aware),
│                        the "In this document" outline + find sheet for the OPEN document
│                        (DocumentOutline: pure outline/find/section counts/stepping;
│                        DocumentOutlineSheet; opened from Options or Command-F),
│                        offline sync + merged or asked conflicts (ConflictSheetView),
│                        documents created on-device (the replay; Home/editor create UI),
│                        documents deleted on-device (runDeletePass, strikethrough rows +
│                        PendingDeleteUndo), photo insert (ImagePreparation),
│                        in-app document links (DocumentLink),
│                        inline rendering (AttributedDocumentProjection) + link
│                        authoring (LinkEditorSheet, the `[[` page picker: PageLinkPicker +
│                        PageLinkPickerView),
│                        the reading surface's style table (EditorBlockStyle:
│                        EditorBlockMetrics, blockTextAppearance, editorBlockDecoration,
│                        EditorBlockAdornment) + the shared EditorDocumentHeader and
│                        EditorScrollTarget (names a block for the native canvas's jump),
│                        "continue reading" (ReadingPositionStore, HideCompletedStore, ReadingPositionSession,
│                        BackToTopPill — see Persistence),
│                        version history with restore (VersionHistoryViewModel,
│                        VersionHistorySheetView — see Networking)
├── Assets.xcassets/

SchriftWatch/            watchOS app — document list, reader and checklist ticks;
                         links SchriftCore; embedded in the iOS app (not the Mac build)

Packages/SchriftCore/    local Swift package — the app's UI-free core (module and
                         library SchriftCore; iOS 26, macOS 26, watchOS 26)
└── Sources/SchriftCore/
    ├── Auth/            SignedInUserStore (the account id offline creation needs),
    │                    CurrentUserCacheStore (the account's *displayed* profile,
    │                    so Profile has a name to show with no network),
    │                    SessionStore (persists session cookies in the Keychain and
    │                    exposes needsReauthentication; its image-cache/media-staging/
    │                    playback clears are injected by SchriftApp), SessionCookies
    │                    (Codable HTTPCookie snapshot), WebLogin (WKWebView cookie
    │                    login, behind #if canImport(WebKit)), KeychainStore
    ├── Collaboration/   Hocuspocus + y-websocket/Yjs layer — pure wire
    │                    codecs (HocuspocusMessage, SyncMessage, AwarenessCodec),
    │                    origin-pinned endpoint builders (CollaborationEndpoint),
    │                    the WebSocket transport (WebSocketConnecting seam +
    │                    URLSessionWebSocket adapter, CollaborationTransport actor,
    │                    CollaborationEvents), the session state machine
    │                    (DocumentCollaborationSession: handshake, inbound
    │                    step2/update bytes to its owner, awareness, disconnect
    │                    classification), AwarenessLimits (the awareness bounds
    │                    NativeAwarenessController reads), and the app-scoped
    │                    DocumentCollaborationManager (dials the native editor's
    │                    socket via nativeTransport, holds our awareness,
    │                    scenePhase suspend/resume, reconnect on the
    │                    ConnectivityMonitor edge) wired in RootView. The native
    │                    editor's NativeCollaborationBinding owns its replica and
    │                    session; nothing here tracks a per-document socket.
    ├── Localization/    in-code catalog: AppLanguage (11 langs), L10nKey,
    │                    Strings+<lang>.swift tables, LocalizationStore, PluralRule,
    │                    RelativeDateFormatterCache (one shared relative-date formatter
    │                    per locale)
    ├── Networking/      actor DocsAPIClient + per-feature endpoint extensions
    │                    (incl. AttachmentEndpoints: multipart upload + media-check;
    │                    PageHistoryEndpoints: a page's versions and restore;
    │                    CollaborationYDocEndpoints: ContentSaveRoute + the Docs 6
    │                    collaboration-server body save), Codable models,
    │                    DocsAPIError, CSRF, ConnectivityMonitor (NWPathMonitor →
    │                    the reconnect trigger for draft sync), LinkReach (the
    │                    reach classifier split out of the pill view)
    ├── Search/          RecentSearchesStore (one list per account)
    ├── Editor/          the UI-free editor model: EditorBlock, MarkdownParser,
    │                    MarkdownSerializer, MarkdownTable (model + parser; the
    │                    layout/view stay in the app's file), MarkdownLinkEditing,
    │                    AttachmentDisplay, ImageLoadPolicy, LeafNestingOverlay,
    │                    DraftSyncDecision, DecodedBlobMemo, the pending stores
    │                    (PendingAttachmentStore, PendingDraftStore,
    │                    PendingDocumentCreateStore, PendingDocumentDeleteStore),
    │                    AttachmentCacheStore, DocumentContentCacheStore
    │   ├── Engine/      EditorSurface (model → UI protocol), BlockIndex
    │   └── Native/      ReplicaManifest, ReplicaStore, ReplicaOwnershipStore,
    │                    ReplicaSaveAdapter, NativeEditCommand, NativeRangeCommand,
    │                    NativeBlockReorder, NativeEditorDiagnostics, NativeMark +
    │                    NativeFormattingCommands, NativeClipboard (UI-free part;
    │                    the app keeps an extension with text-surface members)
    └── Yjs/             two halves. (a) the on-device Markdown→BlockNote→Yjs
                         encoder that builds the base64 content payload for saves
                         (MarkdownYjs, BlockNoteDocument, InlineMarkdown,
                         YjsUpdateEncoder + its YEncoderItem/YEncoderContent model);
                         (b) the CRDT core — Lib0Decoder (read-side lib0 primitives,
                         shared with Collaboration/), YUpdateDecoder (v1 wire
                         model + byte-identical re-encode), the live replica:
                         YContent, YStruct/YItem/YGC/YSkip, YType/YDoc, YStructStore,
                         YDeleteSet, YTransaction, YStructIntegrator, YStateEncoder
                         (B3: encode the live store → v1 update / state vector,
                         byte-identical to yjs), YTextCleanup (B4: remote-change
                         format cleanup), YUndoManager (yjs's
                         UndoManager, the native editor's history) — a
                         literal transliteration of
                         yjs 13.6.33, gc on by default — and YBlockProjection +
                         InlineMarkdownWriter (B5: total, never-trapping read-out of
                         an integrated replica → BlockNote-vocabulary blocks →
                         editor markdown, with per-block fidelity flags); plus the
                         Docs 6 save's incremental half — BlockNoteAlignment (give
                         parsed blocks the server replica's ids) and
                         BlockNoteIncrementalSave (server state + markdown →
                         incremental update via BlockNoteWrite.applyEdit)

SchriftTests/            XCTest suite; mirrors the source tree by directory (see below)
SchriftUITests/          checklist UI tests + isolated production-row host entry point
docs/                    living project docs — architecture.md, offline-and-sync.md,
                         design-system.md, ci.md, testflight-setup.md (see docs/README.md);
                         assets/app-icon/ holds the icon's vector masters + export script
fastlane/ scripts/ .github/workflows/   CI: PR build/test checks + TestFlight release pipeline
ci_scripts/             Xcode Cloud build hooks (ci_post_clone.sh regenerates the project)
project.yml              XcodeGen spec — the source of truth for the Xcode project
Signing.xcconfig         committed signing config; optionally #include?s the git-ignored
                         Local.xcconfig (copy Local.xcconfig.example) holding your
                         DEVELOPMENT_TEAM — never put a team id in project.yml
Gemfile / .ruby-version  fastlane Ruby deps (bundle install)
.swift-format            swift-format config (4-space indent, 120 cols) enforced by PR checks
```

The test tree mirrors the source tree **by directory**: a file at
`Schrift/X/Y.swift` is tested from `SchriftTests/X/`, usually as `YTests.swift` —
but test files are named for the primary type or behavior under test when that
differs from the file name (`YjsUpdateEncoder.swift` → `YjsEncoderTests.swift`,
`WebLoginView.swift`'s coordinator → `WebLoginCoordinatorTests.swift`, the
component style resolvers → `<X>StyleResolverTests.swift`), so search the
mirrored directory before adding a new test file. Package sources are tested
with `@testable import SchriftCore` from `SchriftTests/Core/` (core) and
`SchriftTests/Features/Editor/` (the editor model). The app's test bundle runs them all;
`Packages/SchriftCore/Tests/SchriftCoreTests` links to `Core/` and `Support/`, so `swift test` there
runs the ones that don't need the app. Test doubles and shared
helpers have no source counterpart: fakes live beside the code they fake
(`SchriftTests/Core/Networking/MockURLProtocol.swift`,
`SchriftTests/Core/Auth/FakeKeychainStore.swift` / `FakeCookieStorage.swift`),
and cross-suite helpers live in `SchriftTests/Support/` (`FormatSpecifiers.swift` — `formatArgumentList(of:)`, the localization
gate's parser, itself tested by `FormatSpecifiersTests`; `AsyncTestHelpers.swift`
— the shared `waitUntil` poller and `RequestRecorder`; `RequestBodyHelpers.swift`
— `bodyData(from:)`, which drains `httpBodyStream` because `URLSession` moves
bodies there; `TestImages.swift` — `testPNGData`/`testPixelSize`/`testImageProperties`/
`testJPEGDataWithGPSMetadata`, CoreGraphics fixtures so image tests need no bundle
asset); `ColorContrast.swift` — `relativeLuminance`/`contrastRatio`, the WCAG
helpers behind the contrast invariants). Follow the directory mirror when adding files.
