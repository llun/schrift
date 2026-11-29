import XCTest

/// The unit-test bundle's principal class (`NSPrincipalClass` in `project.yml`): XCTest creates it
/// once, before any test runs.
///
/// Every test stops at its first failed assertion. A test that carried on used to reach a
/// force-unwrap or subscript of the value the failed assertion had just rejected and trap, which
/// kills the test host app: one "Schrift quit unexpectedly" crash report per failing test instead of
/// a failure. A test that needs to keep going sets `continueAfterFailure = true` in its own `setUp`.
@objc(SchriftTestsPrincipal)
final class SchriftTestsPrincipal: NSObject, XCTestObservation {
    override init() {
        super.init()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        testCase.continueAfterFailure = false
    }
}
