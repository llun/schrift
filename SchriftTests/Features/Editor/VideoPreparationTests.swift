import AVFoundation
import XCTest

@testable import Schrift
@testable import SchriftCore

final class VideoPreparationTests: XCTestCase {
    func testStripsLocationAndDeviceDetails() async throws {
        let fixture = try await testMOVDataWithLocationAndDeviceMetadata()
        let source = try await inspectAsset(fixture)
        // Positive control so the test can never pass vacuously.
        XCTAssertNotNil(fixture.range(of: Data("+48.8584".utf8)), "fixture must carry location bytes")
        XCTAssertNotNil(fixture.range(of: Data("SecretModel 17".utf8)), "fixture must carry device model bytes")
        XCTAssertNotNil(fixture.range(of: Data("+51.5007".utf8)), "fixture must carry a user-data location")
        XCTAssertNotNil(fixture.range(of: Data("+35.6586".utf8)), "fixture must carry a timed location")
        XCTAssertTrue(
            source.identifiers.contains(.quickTimeMetadataLocationISO6709),
            "fixture must carry a location metadata item")

        let preparedData = await preparedVideoData(from: fixture, fileExtension: "mov")
        let prepared = try XCTUnwrap(preparedData)
        for secret in ["+48.8584", "+51.5007", "+35.6586", "SecretMake", "SecretModel 17", "SecretOS 27"] {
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

    /// A 3GP keeps its container and loses its metadata too.
    func testStripsA3GPsMetadataAndKeepsItsContainer() async throws {
        let fixture = try await testMOVDataWithLocationAndDeviceMetadata(fileType: .mobile3GPP)
        let secrets = ["SecretAuthor", "SecretTitle", "SecretOS 27"]
        for secret in secrets {
            XCTAssertNotNil(fixture.range(of: Data(secret.utf8)), "fixture must carry \"\(secret)\"")
        }
        let source = try await inspectAsset(fixture, fileExtension: "3gp")
        let preparedData = await preparedVideoData(from: fixture, fileExtension: "3gp")
        let prepared = try XCTUnwrap(preparedData)
        for secret in secrets {
            XCTAssertNil(prepared.range(of: Data(secret.utf8)), "\"\(secret)\" leaked into the upload")
        }
        XCTAssertGreaterThanOrEqual(prepared.count, 12)
        let header = [UInt8](prepared.prefix(12) + Data(count: max(0, 12 - prepared.count)))
        XCTAssertEqual(String(decoding: header[4..<8], as: UTF8.self), "ftyp")
        XCTAssertTrue(
            String(decoding: header[8..<12], as: UTF8.self).hasPrefix("3gp"), "a 3GP container")
        let output = try await inspectAsset(prepared, fileExtension: "3gp")
        XCTAssertEqual(output.videoTrackCount, 1)
        XCTAssertEqual(output.duration.seconds, source.duration.seconds, accuracy: 0.001)
        XCTAssertEqual(output.transform, source.transform)
    }

    /// A movie whose samples live in another file is refused: copying it would upload that file.
    func testAMovieReferringToAnotherFileIsRefused() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let victim = directory.appendingPathComponent("victim.mov")
        try await testMOVDataWithLocationAndDeviceMetadata().write(to: victim)
        let referenced = AVMovie(url: victim, options: nil)
        let reference = try AVMutableMovie(settingsFrom: referenced, options: nil)
        try reference.insertTimeRange(
            CMTimeRange(start: .zero, duration: try await referenced.load(.duration)), of: referenced, at: .zero,
            copySampleData: false)
        let header = directory.appendingPathComponent("reference.mov")
        try reference.writeHeader(to: header, fileType: .mov, options: .truncateDestinationToMovieHeaderOnly)

        let prepared = await preparedVideoData(from: try Data(contentsOf: header), fileExtension: "mov")
        XCTAssertNil(prepared)
    }

    /// QuickTime, MPEG-4 and 3GP are rewritten in any block, named by extension or, failing that,
    /// by content type; a container iOS cannot rewrite goes up as picked.
    func testOnlyQuickTimeMPEG4And3GPAreRewritten() {
        func ext(_ name: String, _ type: String) -> String? {
            videoUploadExtension(fileName: name, contentType: type)
        }
        XCTAssertEqual(ext("clip.mov", "video/quicktime"), "mov")
        XCTAssertEqual(ext("clip.MP4", "application/octet-stream"), "mp4")
        XCTAssertEqual(ext("clip.m4v", "video/x-m4v"), "m4v")
        XCTAssertEqual(ext("clip.3gp", "video/3gpp"), "3gp")
        // iOS cannot write a 3G2; it is rewritten as a 3GP.
        XCTAssertEqual(ext("clip.3g2", "video/3gpp2"), "3gp")
        // A .mov is rewritten whatever it claims to be.
        XCTAssertEqual(ext("clip.mov", "audio/mpeg"), "mov")
        XCTAssertEqual(ext("memo.mp4", "audio/mp4"), "mp4")
        // A renamed or extensionless iPhone video is still rewritten, by its content type.
        XCTAssertEqual(ext("clip", "video/quicktime"), "mov")
        XCTAssertEqual(ext("clip.bin", "video/mp4"), "mp4")
        XCTAssertEqual(ext("clip", "video/3gpp"), "3gp")
        XCTAssertEqual(ext("clip.bin", "video/3gpp2"), "3gp")
        for name in ["clip.webm", "clip.avi", "clip.mkv", "clip"] {
            XCTAssertNil(ext(name, "video/webm"), name)
        }
        XCTAssertNil(ext("notes.pdf", "application/pdf"))
        // Plain audio stays as picked; an audio 3GPP file stays audio.
        XCTAssertNil(ext("song.m4a", "audio/mp4"))
        XCTAssertNil(ext("song.mp3", "audio/mpeg"))
        XCTAssertNil(ext("clip", "audio/3gpp"))
        // iOS types .wma as video/x-ms-wma; it is still audio.
        XCTAssertNil(ext("song.wma", "video/x-ms-wma"))
    }

    /// A video with no telling name or type is still recognised by its first bytes; a WebM, an
    /// audio MPEG-4 and a HEIC image are not.
    func testAnUnnamedVideoIsRecognisedByItsHeader() async throws {
        func ext(_ data: Data) -> String? {
            videoUploadExtension(fileName: "clip", contentType: "application/octet-stream", data: data)
        }
        func ftyp(_ brand: String) -> Data { Data([0, 0, 0, 0x18]) + Data("ftyp\(brand)".utf8) + Data(count: 12) }
        let mov = try await testMOVDataWithLocationAndDeviceMetadata()
        let mp4 = try await testMOVDataWithLocationAndDeviceMetadata(fileType: .mp4)
        XCTAssertEqual(ext(mov), "mov")
        XCTAssertEqual(ext(mp4), "mp4")
        XCTAssertEqual(ext(ftyp("M4V ")), "m4v")
        XCTAssertEqual(ext(ftyp("3gp6")), "3gp")
        XCTAssertEqual(ext(ftyp("3g2a")), "3gp")
        XCTAssertNil(ext(ftyp("M4A ")))
        XCTAssertNil(ext(ftyp("heic")))
        XCTAssertNil(ext(Data([0x1A, 0x45, 0xDF, 0xA3]) + Data(count: 12)), "WebM goes as picked")
        // A name never overrides the header: a movie renamed to look like audio is still rewritten.
        for name in ["song.m4a", "song.aac", "song.wma"] {
            XCTAssertEqual(videoUploadExtension(fileName: name, contentType: "audio/mp4", data: mp4), "mp4", name)
        }
    }

    func testAnAudioOnlyMP4IsRewrittenWithoutItsMetadata() async throws {
        let fixture = try await testAudioOnlyMP4DataWithSoftwareTag()
        XCTAssertNotNil(fixture.range(of: Data("SecretOS 27".utf8)), "fixture must carry its software tag")
        let preparedData = await preparedVideoData(from: fixture, fileExtension: "mp4")
        let prepared = try XCTUnwrap(preparedData)
        XCTAssertNil(prepared.range(of: Data("SecretOS 27".utf8)), "the software tag leaked into the upload")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try prepared.write(to: url)
        let tracks = try await AVURLAsset(url: url).load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.audio])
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
