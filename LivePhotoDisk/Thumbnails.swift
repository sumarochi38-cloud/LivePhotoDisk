import AVFoundation
import ImageIO
import Photos
import UIKit

enum Thumbnails {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 600
        return cache
    }()

    @MainActor
    static func library(_ asset: PHAsset, side: CGFloat) async -> UIImage? {
        let scale = UIScreen.main.scale
        let size = CGSize(width: side * scale, height: side * scale)
        let key = "L\(asset.localIdentifier)-\(Int(side))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat   // a single callback, no degraded pass
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        let image: UIImage? = await withCheckedContinuation { continuation in
            var finished = false
            PHImageManager.default().requestImage(for: asset, targetSize: size, contentMode: .aspectFill, options: options) { image, info in
                guard !finished else { return }
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true { return }
                finished = true
                continuation.resume(returning: image)
            }
        }
        if let image { cache.setObject(image, forKey: key) }
        return image
    }

    static func archive(_ entry: ArchiveEntry, side: CGFloat) async -> UIImage? {
        let key = "A\(entry.id)-\(Int(side))" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let pixels = side * UIScreen.main.scale
        let url = entry.primaryURL
        let kind = entry.kind
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            switch kind {
            case .video: return videoFrame(url, maxPixel: pixels)
            case .live, .photo: return downsample(url, maxPixel: pixels)
            }
        }.value
        if let image { cache.setObject(image, forKey: key) }
        return image
    }

    private static func downsample(_ url: URL, maxPixel: CGFloat) -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel
        ] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        return UIImage(cgImage: image)
    }

    private static func videoFrame(_ url: URL, maxPixel: CGFloat) -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        guard let image = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
        return UIImage(cgImage: image)
    }
}
