import SwiftUI
import XCTest

@testable import Schrift

@MainActor
final class SearchFieldTests: XCTestCase {
    /// Return puts the keyboard away unless the field was given something to do with it.
    func testReturnLeavesTheFieldUnlessItHasAnAction() async throws {
        let plain = try await focusAfterReturn(onSubmit: nil)
        XCTAssertFalse(plain, "Home's search and the iPhone's find")

        var submits = 0
        let stepping = try await focusAfterReturn { submits += 1 }
        XCTAssertTrue(stepping, "the Mac's find: a second Return steps again")
        XCTAssertEqual(submits, 1)
    }

    private func focusAfterReturn(onSubmit: (() -> Void)?) async throws -> Bool {
        let window = try makeTestWindow()
        window.rootViewController = UIHostingController(
            rootView: SearchField(text: .constant("color"), placeholder: "Find", onSubmit: onSubmit)
                .environment(LocalizationStore()))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let field = try XCTUnwrap(textField(in: window))
        XCTAssertTrue(field.becomeFirstResponder())
        try await Task.sleep(for: .milliseconds(100))
        if field.delegate?.textFieldShouldReturn?(field) ?? true { field.sendActions(for: .editingDidEndOnExit) }
        try await Task.sleep(for: .milliseconds(300))
        return field.isFirstResponder
    }

    private func textField(in view: UIView) -> UITextField? {
        (view as? UITextField) ?? view.subviews.lazy.compactMap(textField(in:)).first
    }
}
