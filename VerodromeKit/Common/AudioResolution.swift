import Foundation

/// The short "96/24" form of a lossless file's sample rate and bit depth, as Navidrome's
/// own player writes it.
public enum AudioResolution {
    /// Nil unless the file is lossless and both values are known. `.m4a` counts as lossy
    /// here: it may hold ALAC, but servers before Navidrome 0.66 also reported a bit depth
    /// for AAC, so the numbers can't tell the two apart.
    public static func label(contentType: String?, sampleRate: Int?, bitDepth: Int?) -> String? {
        // One-bit DSD would read as "2822.4/1", which helps nobody.
        guard AudioTranscodeResolver.isLossless(contentType: contentType),
              let sampleRate, sampleRate > 0,
              let bitDepth, bitDepth >= 8 else { return nil }
        let kilohertz = (Double(sampleRate) / 100).rounded() / 10
        let rate = kilohertz == kilohertz.rounded() ? String(Int(kilohertz)) : String(kilohertz)
        return "\(rate)/\(bitDepth)"
    }
}
