import ImageIO
import SwiftUI
import UIKit

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

enum Thumbnail {
    /// Preview of a scan's middle photo. Decoded from HEIC once, then cached as a small JPEG.
    static func load(for scan: Scan, maxPixel: Int = 900) async -> UIImage? {
        await Task.detached(priority: .utility) { () -> UIImage? in
            if let cached = UIImage(contentsOfFile: scan.thumbURL.path) { return cached }
            let images = scan.imageURLs
            guard !images.isEmpty else { return nil }
            let url = images[images.count / 2]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let image = UIImage(cgImage: cg)
            try? image.jpegData(compressionQuality: 0.8)?.write(to: scan.thumbURL, options: .atomic)
            return image
        }.value
    }
}
