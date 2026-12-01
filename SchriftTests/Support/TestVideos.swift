import AVFoundation
import CoreVideo
import Foundation

/// A small movie carrying location and device metadata, its video turned a quarter turn, so tests
/// can prove the upload pipeline strips the metadata and keeps the picture. An MP4 carries only the
/// keys its writer keeps for that container.
func testMOVDataWithLocationAndDeviceMetadata(fileType: AVFileType = .mov, frameCount: Int = 10) async throws -> Data {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let outputURL = directory.appendingPathComponent(fileType == .mp4 ? "fixture.mp4" : "fixture.mov")
    let writer = try AVAssetWriter(outputURL: outputURL, fileType: fileType)

    let metadataPairs: [(AVMetadataIdentifier, String)] =
        fileType == .mp4
        ? [(.commonIdentifierSoftware, "SecretOS 27")]
        : [
            (.quickTimeMetadataLocationISO6709, "+48.8584+002.2945+030.000/"),
            (.quickTimeUserDataLocationISO6709, "+51.5007-000.1246+010.000/"),
            (.quickTimeMetadataMake, "SecretMake"),
            (.quickTimeMetadataModel, "SecretModel 17"),
            (.quickTimeMetadataSoftware, "SecretOS 27"),
        ]
    writer.metadata = metadataPairs.map { identifier, value in
        let item = AVMutableMetadataItem()
        item.identifier = identifier
        item.value = value as NSString
        return item
    }

    let width = 64
    let height = 64
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    input.expectsMediaDataInRealTime = false
    input.transform = CGAffineTransform(rotationAngle: .pi / 2)

    let bufferAttributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input, sourcePixelBufferAttributes: bufferAttributes)

    writer.add(input)
    guard writer.startWriting() else {
        throw writer.error ?? CocoaError(.fileWriteUnknown)
    }
    writer.startSession(atSourceTime: .zero)

    let frameDuration = CMTime(value: 1, timescale: 10)
    for index in 0..<frameCount {
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(5))
        }
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pixelBuffer)
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            throw CocoaError(.fileWriteUnknown)
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let baseAddress = CVPixelBufferGetBaseAddress(buffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
            memset(baseAddress, 0x40, bytesPerRow * height)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        let presentationTime = CMTimeMultiply(frameDuration, multiplier: Int32(index))
        guard adaptor.append(buffer, withPresentationTime: presentationTime) else {
            throw writer.error ?? CocoaError(.fileWriteUnknown)
        }
    }

    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else {
        throw writer.error ?? CocoaError(.fileWriteUnknown)
    }
    return try Data(contentsOf: outputURL)
}
