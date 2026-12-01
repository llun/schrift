import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Whether a picked file goes through `preparedVideoData`: a video block's, or any file whose content
/// type or extension says movie, so a container this app cannot rewrite fails rather than goes up as
/// picked. A renamed or extensionless video still reads as a plain file, and audio stays audio
/// even where iOS gives it a `video/` type (`.wma` is `video/x-ms-wma`).
func isVideoUpload(slotNode: String, fileName: String, contentType: String) -> Bool {
    if slotNode == "video" { return true }
    let ext = (fileName as NSString).pathExtension
    let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
    if slotNode == "audio" || (type?.conforms(to: .audio) == true && type?.conforms(to: .movie) != true) {
        return false
    }
    return contentType.lowercased().hasPrefix("video/") || type?.conforms(to: .movie) == true
}

/// Where `preparedVideoData` keeps the original while it works, removed at launch: a process that
/// dies mid-preparation must not leave a geotagged original behind.
func removeVideoPreparationRoot() {
    try? FileManager.default.removeItem(at: videoPreparationRoot)
}

private var videoPreparationRoot: URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("VideoPreparation", isDirectory: true)
}

/// The video as picked, without the metadata that says where and on what it was recorded.
///
/// Only its video and audio tracks are copied, sample data byte for byte into a new movie, so
/// nothing is re-encoded: the codecs, quality and each track's orientation stay, and so does the
/// container (`fileExtension`), so the upload still agrees with its file name.
///
/// **Privacy:** the new movie carries no movie- or track-level metadata, and timed-metadata,
/// subtitle and other tracks are never copied (their samples would land in the file even if the
/// track were removed afterwards), so the location (QuickTime ISO 6709 and `©xyz`) and the device
/// make, model and software never leave the device. A passthrough `AVAssetExportSession` is not
/// enough: its sharing filter keeps the make, model and software. A track whose samples live in
/// another file is refused, since copying it would upload that file. Nil means the upload must fail
/// rather than send the original bytes.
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

    let directory = videoPreparationRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    } catch {
        return nil
    }
    defer { try? FileManager.default.removeItem(at: directory) }

    let inputURL = directory.appendingPathComponent("input.\(ext)")
    let outputURL = directory.appendingPathComponent("output.\(ext)")
    do {
        try data.write(to: inputURL, options: .completeFileProtectionUntilFirstUserAuthentication)
        // Both guards against a track kept in another file: the restriction when the movie is read,
        // and the per-track check below, which is what a crafted header was shown to slip past.
        let source = AVMovie(
            url: inputURL, options: [AVMovieReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        let tracks = try await source.load(.tracks)
        for track in tracks {
            guard try await track.load(.isSelfContained) else { return nil }
        }
        let kept = tracks.filter { $0.mediaType == .video || $0.mediaType == .audio }
        guard kept.contains(where: { $0.mediaType == .video }) else { return nil }
        let movie = try AVMutableMovie(settingsFrom: source, options: nil)
        movie.metadata = []
        movie.defaultMediaDataStorage = AVMediaDataStorage(url: outputURL, options: nil)
        for track in kept {
            let range = try await track.load(.timeRange)
            guard
                let copy = movie.addMutableTrack(withMediaType: track.mediaType, copySettingsFrom: track, options: nil)
            else { return nil }
            try copy.insertTimeRange(range, of: track, at: range.start, copySampleData: true)
            copy.metadata = []
        }
        try movie.writeHeader(to: outputURL, fileType: fileType, options: .addMovieHeaderToDestination)
        return try Data(contentsOf: outputURL)
    } catch {
        return nil
    }
}
