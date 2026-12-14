import SwiftUI
import XCTest

@testable import Schrift

/// On the Mac, SwiftUI can build a presentation's content once before the stores injected at the
/// app's root reach it, and reading `LocalizationStore` then crashes the app. So every sheet,
/// popover and cover hands the store over itself.
@MainActor
final class PresentationEnvironmentTests: NativeEditingTestCase {
    /// Crashes without the hand-over, but only when run as the Mac app.
    func testTheOutlineOpensWithTheStoreInjectedOnlyAtTheRoot() async throws {
        let harness = try await makeHarness()
        addTeardownBlock { await harness.close() }
        let window = try makeTestWindow()
        window.rootViewController = UIHostingController(
            rootView: NavigationStack {
                NativeEditorView(
                    session: harness.session, title: "Doc", serverOrigin: "https://example.test",
                    externalOutlinePresented: .constant(true), externalOutlineFocusesFind: .constant(false))
            }.environment(LocalizationStore()))
        window.makeKeyAndVisible()
        defer {
            window.rootViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        await waitUntil { window.rootViewController?.presentedViewController?.viewIfLoaded?.window != nil }
    }

    /// The tests run on iPhone, where a missing hand-over does not crash, so the source is checked.
    func testEveryPresentationHandsTheLocalizationStoreOver() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Schrift")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var checked = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let code = try String(contentsOf: file, encoding: .utf8)
                .replacing(/(?m)^\s*\/\/.*$/, with: "")
            for call in code.matches(of: /[ .](sheet|popover|fullScreenCover)(?=\((isPresented|item|\s))/) {
                let arguments = try XCTUnwrap(Self.group("(", ")", in: code[call.range.upperBound...]))
                let content = try XCTUnwrap(Self.group("{", "}", in: code[arguments.endIndex...]))
                XCTAssertTrue(
                    content.contains(/\.environment\((loc|localization|LocalizationStore\(\))\)/),
                    "\(file.lastPathComponent): .\(call.1)(\(arguments.prefix(60)) lacks .environment(loc)")
                checked += 1
            }
        }
        XCTAssertGreaterThanOrEqual(checked, 26, "the presentations were found")
    }

    /// The first balanced group in `text`, delimiters included.
    private static func group(_ open: Character, _ close: Character, in text: Substring) -> Substring? {
        guard let start = text.firstIndex(of: open) else { return nil }
        var depth = 0
        for index in text[start...].indices {
            if text[index] == open { depth += 1 }
            if text[index] == close { depth -= 1 }
            if depth == 0 { return text[start...index] }
        }
        return nil
    }
}
