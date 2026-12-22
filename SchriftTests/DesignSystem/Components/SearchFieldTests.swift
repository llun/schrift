import SwiftUI
import XCTest

@testable import Schrift

@MainActor
final class SearchFieldTests: XCTestCase {
    /// Return puts the keyboard away unless the field was given something to do with it.
    func testReturnLeavesTheFieldUnlessItHasAnAction() async throws {
        // Home's search and the iPhone's find: the keyboard goes and stays away.
        let plain = try await fieldAfterReturn(onSubmit: nil)
        await waitUntil { !plain.isFirstResponder }
        await waitAndConfirmNever { plain.isFirstResponder }

        // The Mac's find: a second Return steps again.
        var submits = 0
        let stepping = try await fieldAfterReturn { submits += 1 }
        await waitUntil { submits == 1 && stepping.isFirstResponder }
        await waitAndConfirmNever { submits > 1 }
        await waitUntil { stepping.isFirstResponder }
    }

    private func fieldAfterReturn(onSubmit: (() -> Void)?) async throws -> UITextField {
        let window = try makeTestWindow()
        window.rootViewController = UIHostingController(
            rootView: SearchField(text: .constant("color"), placeholder: "Find", onSubmit: onSubmit)
                .environment(LocalizationStore()))
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in window.isHidden = true }
        window.layoutIfNeeded()
        let field = try XCTUnwrap(textField(in: window))
        XCTAssertTrue(field.becomeFirstResponder())
        await waitUntil { field.isEditing }
        if field.delegate?.textFieldShouldReturn?(field) ?? true { field.sendActions(for: .editingDidEndOnExit) }
        return field
    }

    private func textField(in view: UIView) -> UITextField? {
        (view as? UITextField) ?? view.subviews.lazy.compactMap(textField(in:)).first
    }
}
