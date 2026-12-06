// swift-tools-version: 6.2
import PackageDescription

// The app's UI-free core (Yjs, networking, collaboration, auth, localization), shared so
// a Mac (Catalyst) or watchOS target can link the same code. No UIKit, no third-party
// dependencies (AGENTS.md).
let package = Package(
    name: "SchriftCore",
    platforms: [.iOS("26.0"), .macOS("26.0"), .watchOS("26.0")],
    products: [.library(name: "SchriftCore", targets: ["SchriftCore"])],
    targets: [.target(name: "SchriftCore")]
)
