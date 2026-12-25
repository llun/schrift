// swift-tools-version: 6.2
import PackageDescription

// SchriftTests/Core and /Support, run on the Mac by `swift test`; the app's test bundle runs them too.
// These need the app (its editor, view models or UIKit), so only it runs them; KeychainStoreTests
// because the Mac's default Keychain ignores the accessibility it checks.
let needsTheApp = [
    "Core/Auth/KeychainStoreTests.swift",
    "Core/Auth/SessionStoreIdentitySideEffectsTests.swift",
    "Core/Auth/SessionStoreRelaunchAccountTests.swift",
    "Core/Collaboration/CollaborationPresenceTests.swift",
    "Core/Collaboration/DocumentCollaborationSessionTests.swift",
    "Core/Collaboration/NativeLiveCollaborationGateTests.swift",
    "Core/Networking/AttachmentEndpointsClientTests.swift",
    "Core/Networking/ImageDataClientTests.swift",
    "Core/Networking/MockURLProtocolIsolationTests.swift",
    "Core/Networking/OfflineAvailabilityTests.swift",
    "Core/Yjs/BlockNoteColumnOracleTests.swift",
    "Core/Yjs/BlockNoteColumnStructureOracleTests.swift",
    "Core/Yjs/BlockNoteInlineOracleTests.swift",
    "Core/Yjs/BlockNoteMediaOracleTests.swift",
    "Core/Yjs/BlockNoteSourceOracleTests.swift",
    "Core/Yjs/BlockNoteTableClipboardOracleTests.swift",
    "Core/Yjs/BlockNoteTableCommandOracleTests.swift",
    "Core/Yjs/BlockNoteTableOracleTests.swift",
    "Core/Yjs/BlockNoteToggleOracleTests.swift",
    "Core/Yjs/BlockNoteTreeOracleTests.swift",
    "Core/Yjs/NativeMarkOracleTests.swift",
    "Support/ColorContrast.swift",
    "Support/DocumentPageFixtures.swift",
    "Support/ListCacheTestServer.swift",
    "Support/TestWindow.swift",
]

// The app's UI-free core (Yjs, networking, collaboration, auth, localization), shared so
// a Mac (Catalyst) or watchOS target can link the same code. No UIKit, no third-party
// dependencies (AGENTS.md).
let package = Package(
    name: "SchriftCore",
    platforms: [.iOS("26.0"), .macOS("26.0"), .watchOS("26.0")],
    products: [.library(name: "SchriftCore", targets: ["SchriftCore"])],
    targets: [
        .target(name: "SchriftCore"),
        .testTarget(name: "SchriftCoreTests", dependencies: ["SchriftCore"], exclude: needsTheApp),
    ]
)
