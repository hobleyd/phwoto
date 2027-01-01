import Photos
import UIKit

enum PhotoLoader {
    static func asset(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    /// Loads a photo at roughly `pixels`, downloading from iCloud if needed. If the full
    /// version hasn't arrived within `timeout`, returns the local preview instead. With
    /// `exact`, the image is no bigger than it needs to be to fill `pixels`; otherwise
    /// Photos may hand back a much larger one it has cached, which is quicker but can be
    /// several times the memory.
    static func image(_ asset: PHAsset, pixels: CGSize, fill: Bool, network: Bool = true,
                      exact: Bool = false, timeout: TimeInterval = 4) async -> UIImage? {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = exact ? .exact : .fast
        options.isNetworkAccessAllowed = network

        let best = BestImage()
        return await withCheckedContinuation { continuation in
            best.onFinish = { continuation.resume(returning: $0) }
            let request = PHImageManager.default().requestImage(
                for: asset, targetSize: pixels, contentMode: fill ? .aspectFill : .aspectFit, options: options
            ) { image, info in
                best.receive(image, final: !(info?[PHImageResultIsDegradedKey] as? Bool ?? false))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if best.finish() { PHImageManager.default().cancelImageRequest(request) }
            }
        }
    }

    /// Crops to exactly `pixels`. Tall photos are cropped more from the bottom, since heads are near the top.
    static func jpeg(_ image: UIImage, croppedTo pixels: CGSize) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: pixels, format: format).jpegData(withCompressionQuality: 0.85) { _ in
            let scale = max(pixels.width / image.size.width, pixels.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (pixels.width - size.width) / 2, y: (pixels.height - size.height) * 0.3,
                                  width: size.width, height: size.height))
        }
    }

    /// Keeps the best image so far and makes sure the continuation resumes exactly once.
    private final class BestImage: @unchecked Sendable {
        var onFinish: ((UIImage?) -> Void)?
        private var image: UIImage?
        private let lock = NSLock()

        func receive(_ new: UIImage?, final: Bool) {
            lock.withLock { image = new ?? image }
            if final { finish() }
        }

        @discardableResult func finish() -> Bool {
            let (callback, image) = lock.withLock {
                defer { onFinish = nil }
                return (onFinish, self.image)
            }
            callback?(image)
            return callback != nil
        }
    }
}

enum PhotoLink {
    static func url(_ id: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "phwoto"
        parts.host = "photo"
        parts.queryItems = [URLQueryItem(name: "id", value: id)]
        return parts.url
    }

    static func id(_ url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
    }
}
