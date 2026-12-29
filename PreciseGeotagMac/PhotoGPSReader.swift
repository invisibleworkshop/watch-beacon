import AppKit
import Foundation
import ImageIO

enum PhotoGPSReader {
    static let photoExtensions = GeotagEngine.photoExtensions

    struct PhotoPin: Identifiable, Hashable {
        var id: String { url.path }
        let url: URL
        let latitude: Double
        let longitude: Double

        var fileName: String { url.lastPathComponent }
    }

    static func photos(in directory: URL, recursive: Bool) -> [URL] {
        GeotagEngine.iterPhotos(in: directory, recursive: recursive)
    }

    static func readCaptureStamp(from url: URL) -> PhotoCaptureStamp? {
        GeotagEngine.readCaptureStamp(from: url)
    }

    static func previewImage(from url: URL, maxPixel: Int = 1200) -> NSImage? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return NSImage(contentsOf: url)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return NSImage(contentsOf: url)
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    static func readPin(from url: URL) -> PhotoPin? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let gps = props[kCGImagePropertyGPSDictionary as String] as? [String: Any]
        else { return nil }

        guard var lat = doubleValue(gps[kCGImagePropertyGPSLatitude as String]),
              var lon = doubleValue(gps[kCGImagePropertyGPSLongitude as String])
        else { return nil }

        if let ref = gps[kCGImagePropertyGPSLatitudeRef as String] as? String,
           ref.uppercased() == "S" {
            lat = -abs(lat)
        }
        if let ref = gps[kCGImagePropertyGPSLongitudeRef as String] as? String,
           ref.uppercased() == "W" {
            lon = -abs(lon)
        }
        guard lat.isFinite, lon.isFinite, abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return PhotoPin(url: url, latitude: lat, longitude: lon)
    }

    private static func doubleValue(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }
}
