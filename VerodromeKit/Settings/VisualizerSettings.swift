import Foundation

/// A sound-driven animation the full-screen player can draw in the artwork's place.
public enum VisualizerStyle: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Frequency bars along a line.
    case bars
    /// Frequency bars around a circle.
    case ring
    /// The waveform as a line.
    case wave
    /// The waveform wrapped into a circle.
    case pulse
    /// Loudness over the last few seconds, scrolling like a seismometer's paper.
    case seismograph

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .bars: "Bars"
        case .ring: "Ring"
        case .wave: "Wave"
        case .pulse: "Pulse"
        case .seismograph: "Seismograph"
        }
    }

    public var detail: String {
        switch self {
        case .bars: "Frequencies in a row"
        case .ring: "Frequencies around a circle"
        case .wave: "The sound wave as a line"
        case .pulse: "The sound wave as a circle"
        case .seismograph: "Loudness scrolling past"
        }
    }

    /// The style a track gets from `styles`. The same track and salt always give the same
    /// answer, so the cover sliding in during a swipe already shows the animation the
    /// track will keep.
    public static func pick(from styles: Set<VisualizerStyle>, trackID: String?, salt: UInt64) -> VisualizerStyle {
        let pool = allCases.filter(styles.contains)
        guard let first = pool.first else { return .bars }
        guard pool.count > 1, let trackID else { return first }
        // FNV-1a: `hashValue` changes between launches and would not be testable.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325 ^ salt
        for byte in trackID.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return pool[Int(hash % UInt64(pool.count))]
    }
}

/// Where the animation shows in the full-screen player.
public enum VisualizerPlacement: String, Codable, CaseIterable, Sendable, Identifiable {
    /// The cover stays; double-tapping it switches to the animation and back.
    case doubleTap
    /// The animation always stands in for the cover.
    case replaceArtwork

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .doubleTap: "On Double Tap"
        case .replaceArtwork: "Instead of Artwork"
        }
    }
}

/// What the animation is drawn in.
public enum VisualizerColorMode: String, Codable, CaseIterable, Sendable, Identifiable {
    /// The color from the cover that shows best on it.
    case artwork
    /// One color of the user's choosing, white included.
    case single
    /// Several colors running into one another across the drawing, slowly moving on.
    case blend

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .artwork: "Match Artwork"
        case .single: "One Color"
        case .blend: "Blended Colors"
        }
    }
}

/// The player's sound animation choices.
public struct VisualizerSettings: Codable, Equatable, Sendable {
    /// Off until the user asks for it.
    public var isEnabled: Bool
    /// The animations a track may be given. Never empty.
    public private(set) var styles: Set<VisualizerStyle>
    public var placement: VisualizerPlacement
    /// With `.doubleTap`: whether the animation is the one currently showing.
    public var isRevealed: Bool
    public var colorMode: VisualizerColorMode
    /// The color for `.single`, as "#RRGGBB". Nil until the user picks one; the app's
    /// accent color stands in until then.
    public var colorHex: String?

    public static let `default` = VisualizerSettings()

    public init(
        isEnabled: Bool = false,
        styles: Set<VisualizerStyle> = Set(VisualizerStyle.allCases),
        placement: VisualizerPlacement = .doubleTap,
        isRevealed: Bool = false,
        colorMode: VisualizerColorMode = .artwork,
        colorHex: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.styles = styles.isEmpty ? Set(VisualizerStyle.allCases) : styles
        self.placement = placement
        self.isRevealed = isRevealed
        self.colorMode = colorMode
        self.colorHex = colorHex
    }

    /// True when the animation is what the artwork slot should be showing.
    public var showsInArtworkSlot: Bool {
        guard isEnabled else { return false }
        switch placement {
        case .replaceArtwork: return true
        case .doubleTap: return isRevealed
        }
    }

    /// True when a double tap on the artwork belongs to the animation, not to lyrics.
    public var takesDoubleTap: Bool { isEnabled && placement == .doubleTap }

    /// Whether `style` can be switched off: the last one left cannot.
    public func canDisable(_ style: VisualizerStyle) -> Bool {
        styles.contains(style) && styles.count > 1
    }

    /// Turns `style` on or off. Turning off the last one left does nothing.
    public mutating func setStyle(_ style: VisualizerStyle, enabled: Bool) {
        if enabled {
            styles.insert(style)
        } else if canDisable(style) {
            styles.remove(style)
        }
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case styles
        case placement
        case isRevealed
        case colorMode
        case colorHex
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        // Names, not the enum, so a style this version doesn't know is skipped rather
        // than failing the whole settings file.
        let names = try c.decodeIfPresent([String].self, forKey: .styles) ?? []
        let known = Set(names.compactMap(VisualizerStyle.init(rawValue:)))
        styles = known.isEmpty ? Set(VisualizerStyle.allCases) : known
        let placementName = try c.decodeIfPresent(String.self, forKey: .placement)
        placement = placementName.flatMap(VisualizerPlacement.init(rawValue:)) ?? .doubleTap
        isRevealed = try c.decodeIfPresent(Bool.self, forKey: .isRevealed) ?? false
        // Up to build 21 the default was a "white" choice, saved whether or not the user
        // had picked it. It is gone, and lands on today's default like any unknown name.
        let colorModeName = try c.decodeIfPresent(String.self, forKey: .colorMode)
        colorMode = colorModeName.flatMap(VisualizerColorMode.init(rawValue:)) ?? .artwork
        colorHex = try c.decodeIfPresent(String.self, forKey: .colorHex)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encode(VisualizerStyle.allCases.filter(styles.contains).map(\.rawValue), forKey: .styles)
        try c.encode(placement.rawValue, forKey: .placement)
        try c.encode(isRevealed, forKey: .isRevealed)
        try c.encode(colorMode.rawValue, forKey: .colorMode)
        try c.encodeIfPresent(colorHex, forKey: .colorHex)
    }
}
