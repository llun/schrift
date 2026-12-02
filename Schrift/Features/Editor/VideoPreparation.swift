import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// The container `preparedVideoData` rewrites a picked file as, or nil when it goes up as picked:
/// QuickTime or MPEG-4 by its extension, else by its content type, else by its first bytes (a
/// renamed or extensionless iPhone video is still rewritten). Other containers (WebM, AVI, MKV),
/// which iOS cannot rewrite, and audio named as audio (.m4a, .mp3, .wma), go up as picked. Applies
/// in any block, audio included.
func videoUploadExtension(fileName: String, contentType: String, data: Data = Data()) -> String? {
    let ext = (fileName as NSString).pathExtension.lowercased()
    if rewritableVideoType(forExtension: ext) != nil { return ext }
    // An .m4a muxed with an `isom` brand would otherwise sniff as an MPEG-4 video.
    if UTType(filenameExtension: ext)?.conforms(to: .audio) == true { return nil }
    switch contentType.lowercased() {
    case "video/quicktime": return "mov"
    case "video/mp4": return "mp4"
    case "video/x-m4v": return "m4v"
    default: return sniffedMovieExtension(data)
    }
}

/// QuickTime or MPEG-4 video by its header: an `ftyp` box with a movie brand, or a QuickTime movie
/// that opens with a `moov`, `mdat` or `wide` atom. Audio (`M4A `) and image (`heic`, `avif`)
/// brands of the same container are not videos and stay nil.
private func sniffedMovieExtension(_ data: Data) -> String? {
    guard data.count >= 12 else { return nil }
    let bytes = [UInt8](data.prefix(12))
    let box = String(decoding: bytes[4..<8], as: UTF8.self)
    if ["moov", "mdat", "wide"].contains(box) { return "mov" }
    guard box == "ftyp" else { return nil }
    switch String(decoding: bytes[8..<12], as: UTF8.self) {
    case "qt  ": return "mov"
    case "M4V ", "M4VH", "M4VP": return "m4v"
    case "isom", "iso2", "iso4", "iso5", "iso6", "mp41", "mp42", "avc1", "dash", "MSNV": return "mp4"
    default: return nil
    }
}

private func rewritableVideoType(forExtension ext: String) -> AVFileType? {
    switch ext.lowercased() {
    case "mov", "qt": .mov
    case "mp4": .mp4
    case "m4v": .m4v
    default: nil
    }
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
/// Only its video and audio tracks are copied (an audio-only MPEG-4 is rewritten too), sample data
/// byte for byte into a new movie, so nothing is re-encoded: the codecs, quality and each track's
/// orientation stay, and so does the container (`fileExtension`, from `videoUploadExtension`).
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
    guard let fileType = rewritableVideoType(forExtension: ext) else { return nil }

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
        guard !kept.isEmpty else { return nil }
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
