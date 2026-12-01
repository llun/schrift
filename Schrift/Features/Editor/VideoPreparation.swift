import AVFoundation
import Foundation

/// The video as picked, without the metadata that says where and on what it was recorded.
///
/// Its sample data is copied into a new movie byte for byte, so nothing is re-encoded: the
/// quality, codecs and size stay, and so does each track's orientation. The new movie keeps the
/// source's container (`fileExtension`), so the upload still agrees with its file name.
///
/// **Privacy:** the new movie carries no movie- or track-level metadata and no timed-metadata
/// track, so the location (QuickTime ISO 6709 and `©xyz`) and the device make, model and
/// software never leave the device. A passthrough `AVAssetExportSession` is not enough: its
/// sharing filter drops the location but keeps the make, model and software, and an empty
/// `metadata` array is read as "copy the source's". Nil means the upload must fail rather than
/// send the original bytes.
func preparedVideoData(from data: Data, fileExtension: String) async -> Data? {
    guard !data.isEmpty else { return nil }
    let ext = fileExtension.lowercased()
    let fileType: AVFileType
    switch ext {
    case "mov", "qt": fileType = .mov
    case "mp4": fileType = .mp4
    case "m4v": fileType = .m4v
    default: return nil
    }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
        return nil
    }
    defer { try? FileManager.default.removeItem(at: directory) }

    let inputURL = directory.appendingPathComponent("input.\(ext)")
    let outputURL = directory.appendingPathComponent("output.\(ext)")
    do {
        try data.write(to: inputURL)
        let source = AVMovie(url: inputURL, options: nil)
        let duration = try await source.load(.duration)
        guard duration.isNumeric, duration > .zero else { return nil }
        let movie = try AVMutableMovie(settingsFrom: source, options: nil)
        movie.defaultMediaDataStorage = AVMediaDataStorage(url: outputURL, options: nil)
        try movie.insertTimeRange(
            CMTimeRange(start: .zero, duration: duration), of: source, at: .zero, copySampleData: true)
        movie.metadata = []
        for track in movie.tracks { track.metadata = [] }
        for track in movie.tracks(withMediaType: .metadata) { movie.removeTrack(track) }
        try movie.writeHeader(to: outputURL, fileType: fileType, options: .addMovieHeaderToDestination)
        return try Data(contentsOf: outputURL)
    } catch {
        return nil
    }
}
