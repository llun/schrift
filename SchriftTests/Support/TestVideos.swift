import AVFoundation
import CoreVideo
import Foundation

/// A small movie carrying location and device metadata, its video turned a quarter turn, so tests
/// can prove the upload pipeline strips the metadata and keeps the picture. An MP4 carries only the
/// keys its writer keeps for that container; a 3GP carries 3GPP user data.
func testMOVDataWithLocationAndDeviceMetadata(fileType: AVFileType = .mov, frameCount: Int = 10) async throws -> Data {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let fileName: String =
        switch fileType {
        case .mp4: "fixture.mp4"
        case .mobile3GPP: "fixture.3gp"
        default: "fixture.mov"
        }
    let outputURL = directory.appendingPathComponent(fileName)
    let writer = try AVAssetWriter(outputURL: outputURL, fileType: fileType)

    let metadataPairs: [(AVMetadataIdentifier, String)] =
        switch fileType {
        case .mp4: [(.commonIdentifierSoftware, "SecretOS 27")]
        case .mobile3GPP:
            [
                (.identifier3GPUserDataAuthor, "SecretAuthor"),
                (.identifier3GPUserDataTitle, "SecretTitle"),
                (.commonIdentifierSoftware, "SecretOS 27"),
            ]
        default:
            [
                (.quickTimeMetadataLocationISO6709, "+48.8584+002.2945+030.000/"),
                (.quickTimeUserDataLocationISO6709, "+51.5007-000.1246+010.000/"),
                (.quickTimeMetadataMake, "SecretMake"),
                (.quickTimeMetadataModel, "SecretModel 17"),
                (.quickTimeMetadataSoftware, "SecretOS 27"),
            ]
        }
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
    // A timed location track, as capture apps record: its samples must not survive either.
    var timedLocation: (AVAssetWriterInput, AVAssetWriterInputMetadataAdaptor)?
    if fileType == .mov {
        let specification: [String: Any] = [
            kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                AVMetadataIdentifier.quickTimeMetadataLocationISO6709.rawValue,
            kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709 as String,
        ]
        var description: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: nil, metadataType: kCMMetadataFormatType_Boxed,
            metadataSpecifications: [specification] as CFArray, formatDescriptionOut: &description)
        let metadataInput = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: description)
        writer.add(metadataInput)
        timedLocation = (metadataInput, AVAssetWriterInputMetadataAdaptor(assetWriterInput: metadataInput))
    }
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

    if let (metadataInput, adaptor) = timedLocation {
        let location = AVMutableMetadataItem()
        location.identifier = .quickTimeMetadataLocationISO6709
        location.value = "+35.6586+139.7454+010.000/" as NSString
        location.dataType = kCMMetadataDataType_QuickTimeMetadataLocation_ISO6709 as String
        while !metadataInput.isReadyForMoreMediaData {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard
            adaptor.append(
                AVTimedMetadataGroup(items: [location], timeRange: CMTimeRange(start: .zero, duration: frameDuration)))
        else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        metadataInput.markAsFinished()
    }
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else {
        throw writer.error ?? CocoaError(.fileWriteUnknown)
    }
    return try Data(contentsOf: outputURL)
}

/// A second of silent AAC in an MPEG-4 file with no video track, carrying a software tag, for the
/// audio-only `.mp4` a file block can receive.
func testAudioOnlyMP4DataWithSoftwareTag() async throws -> Data {
    let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
    defer { try? FileManager.default.removeItem(at: outputURL) }
    let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
    let software = AVMutableMetadataItem()
    software.identifier = .commonIdentifierSoftware
    software.value = "SecretOS 27" as NSString
    writer.metadata = [software]
    let input = AVAssetWriterInput(
        mediaType: .audio,
        outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    writer.startSession(atSourceTime: .zero)

    var pcm = AudioStreamBasicDescription(
        mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, mBytesPerPacket: 2,
        mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    var format: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(
        allocator: nil, asbd: &pcm, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
        extensions: nil, formatDescriptionOut: &format)
    let frames = 44_100
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(
        allocator: nil, memoryBlock: nil, blockLength: frames * 2, blockAllocator: nil, customBlockSource: nil,
        offsetToData: 0, dataLength: frames * 2, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    var sample: CMSampleBuffer?
    if let block, let format {
        CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: frames * 2)
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &sample)
    }
    guard let sample else { throw CocoaError(.fileWriteUnknown) }
    while !input.isReadyForMoreMediaData {
        try await Task.sleep(for: .milliseconds(5))
    }
    guard input.append(sample) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    input.markAsFinished()
    await writer.finishWriting()
    guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    return try Data(contentsOf: outputURL)
}
