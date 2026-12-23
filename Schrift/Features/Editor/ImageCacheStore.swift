import CryptoKit
import Foundation
import ImageIO
import Synchronization
import UIKit

struct ImageCacheScope: Codable, Hashable, Sendable {
    let serverOrigin: String
    let sessionID: String
    init(serverOrigin: String, sessionID: String) {
        self.serverOrigin = serverOrigin
        self.sessionID = sessionID
    }
    init(serverOrigin: String, sessionID: UUID) {
        self.init(serverOrigin: serverOrigin, sessionID: sessionID.uuidString)
    }
}

/// Read source metadata before any bitmap work, including on cold disk loads.
func imageDataIsWithinLimits(_ data: Data) -> Bool {
    guard !data.isEmpty, data.count <= ImageCacheStore.maximumImageBytes,
        let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
        CGImageSourceGetCount(source) > 0,
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        let width = properties[kCGImagePropertyPixelWidth] as? Int,
        let height = properties[kCGImagePropertyPixelHeight] as? Int,
        width > 0, height > 0, width <= 48_000_000 / height
    else { return false }
    return true
}

/// A decoded thumbnail keeps a compressed, oversized image from allocating an unbounded bitmap.
/// The source bytes on disk remain unchanged; this is display-only, never the photo upload path.
func imageThumbnail(at file: URL) -> UIImage? {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
        let image = CGImageSourceCreateThumbnailAtIndex(
            source, 0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary)
    else { return nil }
    return UIImage(cgImage: image)
}

/// Durable, backup-excluded image bytes. Names hash the complete URL, server and authenticated
/// session scope, so query changes, document paths and accounts cannot alias each other's bytes.
/// Unlike the file-attachment cache, even the newest image must fit the strict byte cap.
final class ImageCacheStore: @unchecked Sendable {
    static let maximumImageBytes = 12 * 1024 * 1024
    /// Per canonical directory, bumped by every `removeAll` and shared across instances so a
    /// background write that started before a sign-out clear cannot land afterwards, and concurrent
    /// writes/evictions serialize cleanly.
    private static let generations = Mutex<[String: Int]>([:])

    private let directory: URL
    private let generationKey: String
    private let fileManager: FileManager
    private let countLimit: Int
    private let byteLimit: Int

    init(
        directory: URL? = nil, fileManager: FileManager = .default,
        countLimit: Int = 100, byteLimit: Int = 64 * 1024 * 1024
    ) {
        self.fileManager = fileManager
        self.directory =
            directory
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("dev.llun.Schrift/ImageCache", isDirectory: true)
        self.generationKey = Self.canonicalPath(of: self.directory, fileManager: fileManager)
        self.countLimit = max(0, countLimit)
        self.byteLimit = max(0, byteLimit)
    }

    /// Read before starting an off-main-actor store and passed back as `ifGeneration`.
    var generation: Int { Self.generations.withLock { $0[generationKey, default: 0] } }

    func cachedFileURL(for url: URL, serverOrigin: String, scope: String) -> URL? {
        cachedFileURL(forKey: url.absoluteString, serverOrigin: serverOrigin, scope: scope)
    }

    func cachedFileURL(forKey key: String, serverOrigin: String, scope: String) -> URL? {
        let file = fileURL(forKey: key, serverOrigin: serverOrigin, scope: scope)
        return Self.generations.withLock { _ in
            guard fileManager.fileExists(atPath: file.path) else { return nil }
            try? fileManager.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return file
        }
    }

    func store(
        _ data: Data, for url: URL, serverOrigin: String, scope: String,
        verifiedDecoded: Bool = false, ifGeneration expectedGeneration: Int? = nil
    ) -> URL? {
        store(
            data, forKey: url.absoluteString, serverOrigin: serverOrigin, scope: scope,
            verifiedDecoded: verifiedDecoded, ifGeneration: expectedGeneration)
    }

    func store(
        _ data: Data, forKey key: String, serverOrigin: String, scope: String,
        verifiedDecoded: Bool = false, ifGeneration expectedGeneration: Int? = nil
    ) -> URL? {
        guard countLimit > 0, data.count <= byteLimit, imageDataIsWithinLimits(data) else { return nil }
        let file = fileURL(forKey: key, serverOrigin: serverOrigin, scope: scope)
        return Self.generations.withLock { generations in
            if let expectedGeneration, expectedGeneration != generations[generationKey, default: 0] {
                return nil
            }
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                var folder = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                if !verifiedDecoded {
                    guard imageThumbnail(at: file) != nil else {
                        try? fileManager.removeItem(at: file)
                        return nil
                    }
                }
                evict(protecting: file)
                return fileManager.fileExists(atPath: file.path) ? file : nil
            } catch { return nil }
        }
    }

    func cachedFileURL(for url: URL, scope: ImageCacheScope) -> URL? {
        cachedFileURL(forKey: url.absoluteString, scope: scope)
    }

    func cachedFileURL(forKey key: String, scope: ImageCacheScope) -> URL? {
        cachedFileURL(forKey: key, serverOrigin: scope.serverOrigin, scope: scope.sessionID)
    }

    func store(
        _ data: Data, for url: URL, scope: ImageCacheScope,
        verifiedDecoded: Bool = false, ifGeneration expectedGeneration: Int? = nil
    ) -> URL? {
        store(
            data, forKey: url.absoluteString, scope: scope,
            verifiedDecoded: verifiedDecoded, ifGeneration: expectedGeneration)
    }

    func store(
        _ data: Data, forKey key: String, scope: ImageCacheScope,
        verifiedDecoded: Bool = false, ifGeneration expectedGeneration: Int? = nil
    ) -> URL? {
        store(
            data, forKey: key, serverOrigin: scope.serverOrigin, scope: scope.sessionID,
            verifiedDecoded: verifiedDecoded, ifGeneration: expectedGeneration)
    }

    func remove(_ url: URL, scope: ImageCacheScope) {
        remove(forKey: url.absoluteString, scope: scope)
    }

    func remove(forKey key: String, scope: ImageCacheScope) {
        let file = fileURL(forKey: key, serverOrigin: scope.serverOrigin, scope: scope.sessionID)
        Self.generations.withLock { _ in
            try? fileManager.removeItem(at: file)
        }
    }

    func removeAll() {
        Self.generations.withLock { generations in
            generations[generationKey, default: 0] += 1
            try? fileManager.removeItem(at: directory)
        }
    }

    private static func canonicalPath(of url: URL, fileManager: FileManager) -> String {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while !fileManager.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        return missing.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.path
    }

    private func fileURL(forKey cacheKey: String, serverOrigin: String, scope: String) -> URL {
        // Length framing prevents delimiter collisions in freely constructible inputs.
        let key = [serverOrigin, scope, cacheKey].map { "\($0.utf8.count):\($0)" }.joined()
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    private func evict(protecting newest: URL) {
        guard
            let files = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        else { return }
        let ordered = files.sorted { left, right in
            if left == newest { return right != newest }
            if right == newest { return false }
            let l =
                (try? left.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? .distantPast
            let r =
                (try? right.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? .distantPast
            return l == r ? left.lastPathComponent < right.lastPathComponent : l > r
        }
        var count = 0
        var bytes = 0
        for file in ordered {
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            if count < countLimit && size <= byteLimit - bytes {
                count += 1
                bytes += size
            } else {
                try? fileManager.removeItem(at: file)
            }
        }
    }
}
