import AVFoundation
import XCTest

@testable import Schrift

final class VideoPreparationTests: XCTestCase {
    func testStripsLocationAndDeviceDetails() async throws {
        let fixture = try await testMOVDataWithLocationAndDeviceMetadata()
        let source = try await inspectAsset(fixture)
        // Positive control so the test can never pass vacuously.
        XCTAssertNotNil(fixture.range(of: Data("+48.8584".utf8)), "fixture must carry location bytes")
        XCTAssertNotNil(fixture.range(of: Data("SecretModel 17".utf8)), "fixture must carry device model bytes")
        XCTAssertNotNil(fixture.range(of: Data("+51.5007".utf8)), "fixture must carry a user-data location")
        XCTAssertTrue(
            source.identifiers.contains(.quickTimeMetadataLocationISO6709),
            "fixture must carry a location metadata item")

        let preparedData = await preparedVideoData(from: fixture, fileExtension: "mov")
        let prepared = try XCTUnwrap(preparedData)
        for secret in ["+48.8584", "+51.5007", "SecretMake", "SecretModel 17", "SecretOS 27"] {
            XCTAssertNil(prepared.range(of: Data(secret.utf8)), "\"\(secret)\" leaked into the upload")
        }

        let output = try await inspectAsset(prepared)
        for forbidden: AVMetadataIdentifier in [
            .quickTimeMetadataLocationISO6709,
            .quickTimeUserDataLocationISO6709,
            .quickTimeMetadataMake,
            .quickTimeMetadataModel,
            .quickTimeMetadataSoftware,
        ] {
            XCTAssertFalse(output.identifiers.contains(forbidden), "\(forbidden.rawValue) survived preparation")
        }
        XCTAssertEqual(output.videoTrackCount, 1)
        XCTAssertGreaterThan(source.duration.seconds, 0)
        XCTAssertEqual(output.duration.seconds, source.duration.seconds, accuracy: 0.001)
        XCTAssertEqual(output.transform, source.transform, "a turned video stays turned")
    }

    /// An MP4 keeps its container and loses its metadata too.
    func testStripsAnMP4sMetadataAndKeepsItsContainer() async throws {
        let fixture = try await testMOVDataWithLocationAndDeviceMetadata(fileType: .mp4)
        XCTAssertNotNil(fixture.range(of: Data("SecretOS 27".utf8)), "fixture must carry its software tag")
        let preparedData = await preparedVideoData(from: fixture, fileExtension: "mp4")
        let prepared = try XCTUnwrap(preparedData)
        XCTAssertNil(prepared.range(of: Data("SecretOS 27".utf8)), "the software tag leaked into the upload")
        XCTAssertNotNil(prepared.range(of: Data("ftyp".utf8)), "an MPEG-4 file")
        XCTAssertNil(prepared.range(of: Data("ftypqt".utf8)), "not rewritten as a QuickTime movie")
        let output = try await inspectAsset(prepared, fileExtension: "mp4")
        XCTAssertEqual(output.videoTrackCount, 1)
    }

    func testUnreadableDataReturnsNil() async {
        let invalid = await preparedVideoData(from: Data("not a video".utf8), fileExtension: "mov")
        XCTAssertNil(invalid)
        let empty = await preparedVideoData(from: Data(), fileExtension: "mov")
        XCTAssertNil(empty)
    }

    private func inspectAsset(
        _ data: Data,
        fileExtension: String = "mov"
    ) async throws -> (
        identifiers: Set<AVMetadataIdentifier>, videoTrackCount: Int, duration: CMTime, transform: CGAffineTransform
    ) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("inspect.\(fileExtension)")
        try data.write(to: url)
        let asset = AVURLAsset(url: url)
        let metadata = try await asset.load(.metadata)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let duration = try await asset.load(.duration)
        let transform = try await videoTracks.first?.load(.preferredTransform) ?? .identity
        return (Set(metadata.compactMap(\.identifier)), videoTracks.count, duration, transform)
    }
}
