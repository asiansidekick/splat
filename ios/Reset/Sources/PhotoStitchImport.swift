import CoreGraphics
import Foundation
import ImageIO
import UIKit

/// Photos picked with "Stitch photos into one": read upright, joined by PhotoStitch where they overlap, and saved
/// as a JPEG ready to become a photo reference. Runs off the main thread; everything stays on the phone.
enum PhotoStitchImport {
    struct Panorama: Sendable {
        let jpeg: Data
        /// Which of the photos are in it.
        let members: [Int]
        let round: Bool
    }

    struct Outcome: Sendable {
        var panoramas: [Panorama] = []
        /// Photos that overlap no other photo (imported on their own).
        var loose: [Int] = []
    }

    /// Photos memory may hold at once, in pixels, while stitching.
    private static let pixelBudget = 40_000_000.0

    static func run(_ photos: [Data]) -> Outcome {
        let started = Date()
        let longSide = Int(min(3000, (pixelBudget / Double(max(photos.count, 1)) / 0.75).squareRoot()))
        var pictures: [StitchPicture] = []
        var indexOf: [Int] = []
        var outcome = Outcome()
        for (k, data) in photos.enumerated() {
            if let picture = picture(from: data, longSide: longSide) {
                pictures.append(picture)
                indexOf.append(k)
            } else {
                outcome.loose.append(k)
            }
        }
        let stitched = PhotoStitch.stitch(pictures, log: { Diagnostics.log($0) })
        outcome.loose += stitched.loose.map { indexOf[$0] }
        for panorama in stitched.panoramas {
            guard let jpeg = jpeg(panorama) else {
                outcome.loose += panorama.members.map { indexOf[$0] }
                continue
            }
            outcome.panoramas.append(Panorama(jpeg: jpeg, members: panorama.members.map { indexOf[$0] }, round: panorama.round))
        }
        outcome.loose.sort()
        Diagnostics.log("Stitch photos: \(photos.count) photos, \(outcome.panoramas.count) joined pictures (\(outcome.panoramas.map { "\($0.members.count) photos \($0.round ? "round" : "flat")" }.joined(separator: ", "))), \(outcome.loose.count) on their own, \(String(format: "%.1f", Date().timeIntervalSince(started))) s")
        return outcome
    }

    /// Upright (EXIF orientation applied), at most `longSide` pixels, RGBA; with the lens focal length when known.
    static func picture(from data: Data, longSide: Int) -> StitchPicture? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let width = image.width, height = image.height
        guard width >= 64, height >= 64 else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = rgba.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var focal: Double?
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let mm35 = (exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? NSNumber)?.doubleValue, mm35 > 5 {
            // 35 mm equivalent: the frame's diagonal is 43.27 mm.
            let diagonal = (Double(width * width + height * height)).squareRoot()
            focal = mm35 / 43.27 * diagonal
        }
        return StitchPicture(width: width, height: height, rgba: rgba, focal: focal)
    }

    static func jpeg(_ panorama: StitchPanorama) -> Data? {
        let data = Data(panorama.rgba) as CFData
        guard let provider = CGDataProvider(data: data),
              let image = CGImage(
                width: panorama.width, height: panorama.height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: panorama.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider,
                decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: 0.92)
    }
}
