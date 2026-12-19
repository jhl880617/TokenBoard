import CryptoKit
import Foundation
import ImageIO
import UIKit

/// 统一图片与媒体本地磁盘缓存（Application Support，排除 iCloud 备份）。
/// 采用 1 GB LRU 上限 + 30 天未访问自动清理，保证加载过一次的图片重启 App 也能秒开。
final class MediaDiskCache: @unchecked Sendable {
    static let shared = MediaDiskCache()

    static let maxDiskBytes: Int64 = 1024 * 1024 * 1024      // 1 GB
    static let trimTargetBytes: Int64 = 768 * 1024 * 1024    // 768 MB
    static let maxAgeSeconds: TimeInterval = 30 * 24 * 3600  // 30 天未访问清理

    private let ioQueue = DispatchQueue(label: "com.taoxu.tokenboard.mediacache", qos: .utility)
    private let rootDirectory: URL
    private let lock = NSLock()
    private var writesSinceLastTrim = 0
    private var lastCleanupDate: Date = .distantPast

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("TokenBoardMediaCache", isDirectory: true)
        self.rootDirectory = dir
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDir = dir
        try? mutableDir.setResourceValues(values)
    }

    func loadData(forKey key: String) -> Data? {
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
        ioQueue.async {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        }
        return data
    }

    func saveData(_ data: Data, forKey key: String) {
        guard !data.isEmpty, Int64(data.count) <= Self.maxDiskBytes / 4 else { return }
        let url = fileURL(forKey: key)
        ioQueue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
            self.noteWriteAndMaybeTrim()
        }
    }

    func removeData(forKey key: String) {
        let url = fileURL(forKey: key)
        ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func schedulePeriodicCleanup(force: Bool = false) {
        lock.lock()
        let now = Date()
        let shouldRun = force || now.timeIntervalSince(lastCleanupDate) > 6 * 3600
        if shouldRun { lastCleanupDate = now }
        lock.unlock()
        guard shouldRun else { return }

        ioQueue.async { [weak self] in
            self?.trimIfNeeded(pruneExpired: true)
        }
    }

    func currentSizeBytes() -> Int64 {
        Self.directorySizeBytes(at: rootDirectory)
    }

    func clearAll() async {
        await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                let manager = FileManager.default
                try? manager.removeItem(at: self.rootDirectory)
                try? manager.createDirectory(at: self.rootDirectory, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var mutableDir = self.rootDirectory
                try? mutableDir.setResourceValues(values)
                continuation.resume()
            }
        }
    }

    static func directorySizeBytes(at directory: URL) -> Int64 {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        guard let enumerator = manager.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { continue }
            total += Int64(values.fileSize ?? 0)
        }
        return total
    }

    static func formattedSize(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 MB" }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = bytes < 1024 * 1024 ? [.useKB] : (bytes >= 1024 * 1024 * 1024 ? [.useGB, .useMB] : [.useMB])
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    private func noteWriteAndMaybeTrim() {
        lock.lock()
        writesSinceLastTrim += 1
        let shouldTrim = writesSinceLastTrim >= 16
        if shouldTrim { writesSinceLastTrim = 0 }
        lock.unlock()
        if shouldTrim {
            trimIfNeeded(pruneExpired: true)
        }
    }

    private func trimIfNeeded(pruneExpired: Bool) {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? manager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-Self.maxAgeSeconds)
        var entries: [(url: URL, size: Int64, mtime: Date)] = []
        var totalSize: Int64 = 0

        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            let mtime = values.contentModificationDate ?? .distantPast
            if pruneExpired && mtime < cutoff {
                try? manager.removeItem(at: url)
                continue
            }
            entries.append((url, size, mtime))
            totalSize += size
        }

        guard totalSize > Self.maxDiskBytes else { return }
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            guard totalSize > Self.trimTargetBytes else { break }
            try? manager.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }

    private func fileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return rootDirectory.appendingPathComponent("\(name).bin")
    }

    /// 后台生成压缩后的预览图字节（不透明图走 JPEG，带透明通道保留 PNG），大幅降低磁盘占用并加速列表秒开。
    static func compressedImageData(
        from rawData: Data,
        maxPixelSize: CGFloat,
        jpegQuality: CGFloat = 0.78
    ) -> (image: UIImage, data: Data)? {
        let image = downsample(data: rawData, maxPixelSize: maxPixelSize) ?? UIImage(data: rawData)
        guard let image else { return nil }
        if hasAlpha(image), let png = image.pngData() {
            return (image, png)
        }
        if let jpeg = image.jpegData(compressionQuality: jpegQuality) {
            return (image, jpeg)
        }
        if let png = image.pngData() {
            return (image, png)
        }
        return (image, rawData)
    }

    static func downsample(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return UIImage(data: data)
        }
        return UIImage(cgImage: cgImage)
    }

    private static func hasAlpha(_ image: UIImage) -> Bool {
        guard let alpha = image.cgImage?.alphaInfo else { return false }
        switch alpha {
        case .first, .last, .premultipliedFirst, .premultipliedLast:
            return true
        default:
            return false
        }
    }
}
