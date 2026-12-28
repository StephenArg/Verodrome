import Foundation

/// A full-screen view for a phone that is playing music and left alone: on a desk, a
/// stand or a nightstand. Each has one layout for upright and one for sideways.
public enum ListeningScreen: String, Codable, CaseIterable, Sendable, Identifiable {
    /// The album cover, large.
    case cover
    /// The time of day, large.
    case clock
    /// The cover as the label of a turning record.
    case record
    /// The sound animation, edge to edge.
    case sound
    /// The cover's colors drifting slowly behind the song's name.
    case colors

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .cover: "Cover"
        case .clock: "Clock"
        case .record: "Record"
        case .sound: "Sound"
        case .colors: "Colors"
        }
    }

    public var detail: String {
        switch self {
        case .cover: "The album cover, large"
        case .clock: "The time, with the song below"
        case .record: "A record that turns while music plays"
        case .sound: "An animation that moves with the music"
        case .colors: "The cover's colors, slowly drifting"
        }
    }
}

/// When the next of the selected screens takes over.
public enum ListeningScreenChange: String, Codable, CaseIterable, Sendable, Identifiable {
    case everySong
    case everyMinute
    case everyFiveMinutes

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .everySong: "Every Song"
        case .everyMinute: "Every Minute"
        case .everyFiveMinutes: "Every 5 Minutes"
        }
    }

    /// Seconds between changes. Nil when it is the song that decides.
    public var interval: TimeInterval? {
        switch self {
        case .everySong: nil
        case .everyMinute: 60
        case .everyFiveMinutes: 300
        }
    }
}

/// How long the player has to be left alone before a screen appears, in seconds.
public enum ListeningScreenDelay: Int, Codable, CaseIterable, Sendable, Identifiable {
    case tenSeconds = 10
    case twentySeconds = 20
    case thirtySeconds = 30
    case oneMinute = 60

    public var id: Int { rawValue }

    public var label: String {
        self == .oneMinute ? "1 Minute" : "\(rawValue) Seconds"
    }
}

/// Whether the phone may lock itself while a screen shows.
public enum ListeningScreenWake: String, Codable, CaseIterable, Sendable, Identifiable {
    /// On for as long as the phone charges, and for a while on battery.
    case automatic
    case always
    case never

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .automatic: "Automatic"
        case .always: "Always"
        case .never: "Never"
        }
    }

    /// Seconds `.automatic` keeps the screen on without a charger.
    public static let batteryLimit: TimeInterval = 600

    /// Seconds to keep the screen on, `.infinity` for no limit and 0 for not at all.
    public func limit(isCharging: Bool, isLowPower: Bool) -> TimeInterval {
        switch self {
        case .always: .infinity
        case .never: 0
        case .automatic: isCharging ? .infinity : (isLowPower ? 0 : Self.batteryLimit)
        }
    }
}

/// The iPhone's listening screen choices.
public struct ListeningScreenSettings: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    /// The screens to go through. One means always that one. Never empty.
    public private(set) var screens: Set<ListeningScreen>
    /// The screens for a phone lying on its side. Nil uses `screens` there too.
    public private(set) var sidewaysScreens: Set<ListeningScreen>?
    public var change: ListeningScreenChange
    public var delay: ListeningScreenDelay
    /// Turning the phone on its side brings up a screen right away.
    public var opensWhenTurned: Bool
    public var wake: ListeningScreenWake

    public static let `default` = ListeningScreenSettings()

    public init(
        isEnabled: Bool = true,
        screens: Set<ListeningScreen> = Set(ListeningScreen.allCases),
        sidewaysScreens: Set<ListeningScreen>? = nil,
        change: ListeningScreenChange = .everySong,
        delay: ListeningScreenDelay = .twentySeconds,
        opensWhenTurned: Bool = true,
        wake: ListeningScreenWake = .automatic
    ) {
        self.isEnabled = isEnabled
        self.screens = screens.isEmpty ? Set(ListeningScreen.allCases) : screens
        self.sidewaysScreens = sidewaysScreens.flatMap { $0.isEmpty ? nil : $0 }
        self.change = change
        self.delay = delay
        self.opensWhenTurned = opensWhenTurned
        self.wake = wake
    }

    /// Sideways has a selection of its own.
    public var separatesSideways: Bool {
        get { sidewaysScreens != nil }
        set {
            guard newValue != separatesSideways else { return }
            sidewaysScreens = newValue ? screens : nil
        }
    }

    public func selection(sideways: Bool) -> Set<ListeningScreen> {
        sideways ? sidewaysScreens ?? screens : screens
    }

    /// Whether `screen` can be taken out: the last one left cannot.
    public func canDisable(_ screen: ListeningScreen, sideways: Bool) -> Bool {
        let selected = selection(sideways: sideways)
        return selected.contains(screen) && selected.count > 1
    }

    /// Puts `screen` in or takes it out. Taking out the last one left does nothing.
    public mutating func setScreen(_ screen: ListeningScreen, enabled: Bool, sideways: Bool) {
        guard enabled || canDisable(screen, sideways: sideways) else { return }
        var selected = selection(sideways: sideways)
        if enabled { selected.insert(screen) } else { selected.remove(screen) }
        if sideways, separatesSideways { sidewaysScreens = selected } else { screens = selected }
    }

    /// The screen after `step` changes, going through the selection in order and round.
    public func screen(atStep step: Int, sideways: Bool) -> ListeningScreen {
        let pool = ListeningScreen.allCases.filter(selection(sideways: sideways).contains)
        guard !pool.isEmpty else { return .cover }
        let index = step % pool.count
        return pool[index < 0 ? index + pool.count : index]
    }

    // MARK: - Codable

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case screens
        case sidewaysScreens
        case change
        case delay
        case opensWhenTurned
        case wake
    }

    /// Reads names rather than the enums, so a choice this version doesn't know falls back
    /// to its default instead of failing the whole settings file.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func known(_ key: CodingKeys) throws -> Set<ListeningScreen>? {
            try c.decodeIfPresent([String].self, forKey: key).map { Set($0.compactMap(ListeningScreen.init(rawValue:))) }
        }
        self.init(
            isEnabled: try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true,
            screens: try known(.screens) ?? [],
            sidewaysScreens: try known(.sidewaysScreens),
            change: try c.decodeIfPresent(String.self, forKey: .change).flatMap(ListeningScreenChange.init(rawValue:)) ?? .everySong,
            delay: try c.decodeIfPresent(Int.self, forKey: .delay).flatMap(ListeningScreenDelay.init(rawValue:)) ?? .twentySeconds,
            opensWhenTurned: try c.decodeIfPresent(Bool.self, forKey: .opensWhenTurned) ?? true,
            wake: try c.decodeIfPresent(String.self, forKey: .wake).flatMap(ListeningScreenWake.init(rawValue:)) ?? .automatic
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        func names(_ screens: Set<ListeningScreen>) -> [String] {
            ListeningScreen.allCases.filter(screens.contains).map(\.rawValue)
        }
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encode(names(screens), forKey: .screens)
        try c.encodeIfPresent(sidewaysScreens.map(names), forKey: .sidewaysScreens)
        try c.encode(change.rawValue, forKey: .change)
        try c.encode(delay.rawValue, forKey: .delay)
        try c.encode(opensWhenTurned, forKey: .opensWhenTurned)
        try c.encode(wake.rawValue, forKey: .wake)
    }
}
