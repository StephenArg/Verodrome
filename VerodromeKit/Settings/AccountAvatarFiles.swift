import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Where an account's own picture is kept, and how a photo the user picks becomes one.
public struct AccountAvatarFiles: Sendable {
    public static let shared = AccountAvatarFiles(
        directory: URL.applicationSupportDirectory.appendingPathComponent("AccountAvatars", isDirectory: true)
    )

    /// Edge of a stored picture, in pixels. The largest it is ever drawn is the picker's
    /// preview, a little over 100 points across.
    public static let pixelSide = 512

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func url(for accountKey: AccountInfo.Key) -> URL {
        directory.appendingPathComponent(accountKey.storageKey).appendingPathExtension("jpg")
    }

    public func hasPhoto(for accountKey: AccountInfo.Key) -> Bool {
        FileManager.default.fileExists(atPath: url(for: accountKey).path)
    }

    /// Stores `imageData` as the account's picture, replacing any it already had.
    @discardableResult
    public func savePhoto(from imageData: Data, for accountKey: AccountInfo.Key) throws -> URL {
        guard let jpeg = Self.squareJPEG(from: imageData) else { throw PhotoError.unreadable }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = url(for: accountKey)
        try jpeg.write(to: destination, options: .atomic)
        return destination
    }

    public func removePhoto(for accountKey: AccountInfo.Key) {
        try? FileManager.default.removeItem(at: url(for: accountKey))
    }

    /// Deletes the pictures of accounts that are gone, so a removed account doesn't leave
    /// someone's photo behind.
    public func prune(keeping accountKeys: [AccountInfo.Key]) {
        let kept = Set(accountKeys.map { url(for: $0).lastPathComponent })
        let stored = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in stored where !kept.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    public enum PhotoError: Error {
        /// The data isn't an image this device can read.
        case unreadable
    }

    /// The middle square of an image, scaled down to `side` pixels and encoded as JPEG.
    /// A smaller image is cropped but not enlarged. Nil when the data isn't a readable image.
    public static func squareJPEG(from imageData: Data, side: Int = pixelSide) -> Data? {
        guard side > 0,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width > 0, height > 0
        else { return nil }

        // ImageIO decodes straight to a reduced bitmap, so a 48-megapixel photo is never
        // held in memory whole, and it turns the pixels the way the photo's orientation
        // says. The limit applies to the longer edge; it is set so the shorter one still
        // reaches `side`. Past 4:1 that would decode a very large strip for nothing.
        let aspect = min(max(width, height) / min(width, height), 4)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int((Double(side) * aspect).rounded(.up)),
        ]
        guard let reduced = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }

        let edge = min(reduced.width, reduced.height)
        let middle = CGRect(
            x: (reduced.width - edge) / 2,
            y: (reduced.height - edge) / 2,
            width: edge,
            height: edge
        )
        guard let square = reduced.cropping(to: middle) else { return nil }

        // Redrawn onto an opaque sRGB canvas: JPEG has no transparency, and a cut-out PNG
        // would otherwise come out on black.
        let outputSide = min(edge, side)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(
                  data: nil,
                  width: outputSide,
                  height: outputSide,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              )
        else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: outputSide, height: outputSide)
        canvas.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        canvas.fill(bounds)
        canvas.interpolationQuality = .high
        canvas.draw(square, in: bounds)
        guard let flattened = canvas.makeImage() else { return nil }

        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            encoded, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination,
            flattened,
            [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return encoded as Data
    }
}
