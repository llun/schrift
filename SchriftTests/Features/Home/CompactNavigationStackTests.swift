import SwiftUI
import XCTest

@testable import Schrift

/// Folding an iPhone Duo puts the stack on screen with a page already open. No tool folds the
/// simulator from a test, so this pins what the fix rests on: push after appearing, keep the path.
@MainActor
final class CompactNavigationStackTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var path = [1]
        var listAppeared = false
    }

    private struct Host: View {
        @ObservedObject var model: Model
        var body: some View {
            CompactNavigationStack(path: $model.path) {
                Text("List")
                    // A stack that is deep from the start never shows its list.
                    .background { DidAppear { model.listAppeared = true } }
                    .navigationDestination(for: Int.self) { Text("Page \($0)") }
            }
        }
    }

    private func stack(in controller: UIViewController) -> UINavigationController? {
        (controller as? UINavigationController)
            ?? controller.children.lazy.compactMap { self.stack(in: $0) }.first
    }

    func testAnOpenPageIsPushedOnlyAfterTheStackAppears() async throws {
        let model = Model()
        let host = UIHostingController(rootView: Host(model: model))
        let window = try makeTestWindow()
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        await waitUntil { self.stack(in: host)?.viewControllers.count == 2 }
        XCTAssertTrue(model.listAppeared, "the page is pushed over a list that is on screen")
        XCTAssertEqual(model.path, [1], "waiting must not close the page")

        stack(in: host)?.popViewController(animated: false)
        await waitUntil { model.path.isEmpty }
    }
}
