import Foundation

/// The four ReplayGain values a file can carry. Gains are in dB, peaks relative to full
/// scale (1.0).
public struct ReplayGainTags: Sendable, Hashable {
    public var trackGain: Double?
    public var trackPeak: Double?
    public var albumGain: Double?
    public var albumPeak: Double?

    public init(trackGain: Double? = nil, trackPeak: Double? = nil, albumGain: Double? = nil, albumPeak: Double? = nil) {
        self.trackGain = trackGain
        self.trackPeak = trackPeak
        self.albumGain = albumGain
        self.albumPeak = albumPeak
    }

    /// The gain to play at, with the peak that belongs to it: the track's own, or the
    /// album's when the track has none.
    public var preferred: (gain: Double, peak: Double?)? {
        if let trackGain { return (trackGain, trackPeak) }
        if let albumGain { return (albumGain, albumPeak) }
        return nil
    }

    /// What the engine should apply, in dB. A boost stops where the loudest sample reaches
    /// full scale, since going past it clips. Cuts are never changed.
    public static func playbackGain(gain: Double?, peak: Double?) -> Float {
        guard let gain, gain.isFinite else { return 0 }
        guard gain > 0, let peak, peak.isFinite, peak > 0 else { return Float(gain) }
        let headroom = max(0, -20 * log10(peak))
        return Float(min(gain, headroom))
    }
}
