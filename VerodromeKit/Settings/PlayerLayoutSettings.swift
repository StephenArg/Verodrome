import Foundation

/// A button in the row at the bottom of the full-screen player.
public enum PlayerButton: String, Codable, CaseIterable, Sendable, Identifiable {
    case airPlay
    case lyrics
    case speed
    case share
    case playlist
    case sleepTimer
    case queue

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .airPlay: "AirPlay"
        case .lyrics: "Lyrics"
        case .speed: "Playback Speed"
        case .share: "Share"
        case .playlist: "Add to Playlist"
        case .sleepTimer: "Sleep Timer"
        case .queue: "Queue"
        }
    }

    public var systemImage: String {
        switch self {
        case .airPlay: "airplayaudio"
        case .lyrics: "text.quote"
        case .speed: "gauge.open.with.lines.needle.33percent"
        case .share: "square.and.arrow.up"
        case .playlist: "plus.circle"
        case .sleepTimer: "moon.zzz"
        case .queue: "list.bullet"
        }
    }
}

/// What the full-screen player shows around the song, and the order of its bottom row.
public struct PlayerLayoutSettings: Codable, Equatable, Sendable {
    /// The bottom row, left to right. May be empty: everything in it is also in the
    /// player's menu or in Control Center.
    public private(set) var buttons: [PlayerButton]
    /// The heart beside the title, or the + that stands in for it.
    public var showsFavorite: Bool
    /// The album's name at the top.
    public var showsAlbum: Bool
    public var showsArtist: Bool
    /// Download state and the explicit mark, beside the artist.
    public var showsBadges: Bool

    public static let `default` = PlayerLayoutSettings()

    /// The layout before anyone has changed it. With the heart and + combined, adding to a
    /// playlist is beside the title already, and the sleep timer has its place in the row.
    public static func standard(combinesFavoriteAndPlaylists: Bool) -> PlayerLayoutSettings {
        var layout = PlayerLayoutSettings()
        layout.setCombined(combinesFavoriteAndPlaylists)
        return layout
    }

    public init(
        buttons: [PlayerButton] = [.airPlay, .lyrics, .speed, .share, .playlist, .queue],
        showsFavorite: Bool = true,
        showsAlbum: Bool = true,
        showsArtist: Bool = true,
        showsBadges: Bool = true
    ) {
        self.buttons = Self.unique(buttons)
        self.showsFavorite = showsFavorite
        self.showsAlbum = showsAlbum
        self.showsArtist = showsArtist
        self.showsBadges = showsBadges
    }

    public var hiddenButtons: [PlayerButton] { PlayerButton.allCases.filter { !buttons.contains($0) } }

    public mutating func setButtons(_ buttons: [PlayerButton]) { self.buttons = Self.unique(buttons) }

    /// Follows the heart and + being combined or split up: the sleep timer takes Add to
    /// Playlist's place in the row, or gives it back. A row with both, or without the one
    /// that would leave, is the user's own doing and stays as it is.
    public mutating func setCombined(_ isCombined: Bool) {
        let leaving: PlayerButton = isCombined ? .playlist : .sleepTimer
        let arriving: PlayerButton = isCombined ? .sleepTimer : .playlist
        guard let index = buttons.firstIndex(of: leaving), !buttons.contains(arriving) else { return }
        buttons[index] = arriving
    }

    /// How much larger the row's icons are drawn when there are fewer than the usual six.
    public static func iconScale(buttonCount: Int) -> Double {
        switch buttonCount {
        case ...2: 1.4
        case 3: 1.3
        case 4: 1.2
        case 5: 1.1
        default: 1
        }
    }

    private static func unique(_ buttons: [PlayerButton]) -> [PlayerButton] {
        var seen: Set<PlayerButton> = []
        return buttons.filter { seen.insert($0).inserted }
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case buttons
        case showsFavorite
        case showsAlbum
        case showsArtist
        case showsBadges
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let standard = PlayerLayoutSettings.default
        // Names, not the enum, so a button this version doesn't know is skipped rather than
        // failing the whole settings file.
        let names = try c.decodeIfPresent([String].self, forKey: .buttons)
        self.init(
            buttons: names.map { $0.compactMap(PlayerButton.init(rawValue:)) } ?? standard.buttons,
            showsFavorite: try c.decodeIfPresent(Bool.self, forKey: .showsFavorite) ?? true,
            showsAlbum: try c.decodeIfPresent(Bool.self, forKey: .showsAlbum) ?? true,
            showsArtist: try c.decodeIfPresent(Bool.self, forKey: .showsArtist) ?? true,
            showsBadges: try c.decodeIfPresent(Bool.self, forKey: .showsBadges) ?? true
        )
    }
}
