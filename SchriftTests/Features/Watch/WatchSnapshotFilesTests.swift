import XCTest

@testable import Schrift

final class WatchSnapshotFilesTests: XCTestCase {
    func testOnlySnapshotsNoTransferNeedsAreRemoved() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("WatchSnapshotFilesTests.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in ["watch-snapshot-old.json", "watch-snapshot-queued.json", "other.json"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }

        removeLeftoverWatchSnapshots(in: directory, keeping: ["watch-snapshot-queued.json"])

        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)),
            ["watch-snapshot-queued.json", "other.json"])
    }
}
