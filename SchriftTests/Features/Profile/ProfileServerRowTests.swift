import XCTest

@testable import Schrift
@testable import SchriftCore

/// The Server section's row says which server this is and whether it is reachable. It used to
/// wear a chevron and ask "Disconnect from …?" when tapped, which reads as a screen to open and
/// then asks to sign you out; signing out has its own row.
final class ProfileServerRowTests: XCTestCase {
    func testTheRowNamesTheServerAndItsConnectionState() {
        let connected = profileServerRow(host: "docs.example.org", isOffline: false)
        XCTAssertEqual(connected.host, "docs.example.org")
        XCTAssertEqual(connected.statusKey, .profile_connected)
        XCTAssertEqual(connected.tone, .success)

        let offline = profileServerRow(host: "docs.example.org", isOffline: true)
        XCTAssertEqual(offline.statusKey, .profile_offline)
        XCTAssertEqual(offline.tone, .neutral, "an unreachable server is not a success")
    }

    /// The row is information: it carries a host, a status and a tone — no action, so there is
    /// nothing for a tap to do, and no chevron to promise otherwise.
    func testTheRowCarriesNothingToTap() {
        let row = profileServerRow(host: "docs.example.org", isOffline: false)
        XCTAssertEqual(
            row, ProfileServerRowModel(host: "docs.example.org", statusKey: .profile_connected, tone: .success))
    }
}
