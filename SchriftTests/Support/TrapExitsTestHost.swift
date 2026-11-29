import XCTest

/// The unit-test bundle's principal class (`NSPrincipalClass` in `project.yml`): XCTest creates it
/// once, before any test runs.
///
/// A Swift trap in a test (a force-unwrap, an out-of-range subscript, `try!`) kills the test host
/// app, and macOS files a "Schrift quit unexpectedly" crash report for each one. The handler kills
/// the host itself instead, which files none: `xcodebuild` fails the run, names the test and
/// relaunches the host for the remaining tests. The log keeps the trap's `Fatal error:` line; for
/// a backtrace, rerun that test under the debugger, which still stops at the trap first.
/// (`_exit` also files no report, but `xcodebuild` then hangs after the last test.)
///
/// `continueAfterFailure = false` is not the answer: on Xcode 27 it does not stop a nonisolated
/// `async` test, and a failing `@MainActor` `async` test with an `async` `tearDown` hangs the run.
@objc(SchriftTestsPrincipal)
final class SchriftTestsPrincipal: NSObject {
    override init() {
        super.init()
        // SIGTRAP is a Swift trap on arm64, SIGILL on x86_64.
        for trap in [SIGTRAP, SIGILL] {
            signal(trap) { _ in kill(getpid(), SIGKILL) }
        }
    }
}
