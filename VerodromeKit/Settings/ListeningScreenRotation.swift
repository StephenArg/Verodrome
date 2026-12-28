import Foundation

/// Decides which of the selected listening screens shows, song by song.
///
/// The ones with lyrics only take part when the song has lyrics to follow. When they are all
/// that is selected, any other song gets one of the rest at random.
public struct ListeningScreenRotation: Equatable, Sendable {
    /// What is known about the song's lyrics.
    public enum Lyrics: Sendable {
        case loading
        /// None at all, or without the times it takes to follow them.
        case none
        case timed
    }

    public private(set) var current = ListeningScreen.cover
    /// Where the round through the selection is.
    private var lastPicked: ListeningScreen?
    /// `current` isn't one the user selected.
    private var isStandIn = false
    private var isChangeDue = true
    private var song: UUID?

    public init() {}

    /// Another song is playing, or perhaps the same one still.
    public mutating func play(_ song: UUID?, change: ListeningScreenChange) {
        guard song != self.song else { return }
        self.song = song
        if change == .everySong { isChangeDue = true }
    }

    /// It is time for the next screen.
    public mutating func moveOn() { isChangeDue = true }

    /// Changes `current` if a change is due or it doesn't suit the song or the way the phone
    /// is held.
    /// - Parameter isOpening: Nothing is on screen yet. Otherwise what is there stays until
    ///   it is known whether the song has lyrics, instead of changing twice.
    public mutating func settle(
        _ settings: ListeningScreenSettings,
        sideways: Bool,
        lyrics: Lyrics,
        isOpening: Bool = false
    ) {
        let selected = settings.selection(sideways: sideways)
        if lyrics == .loading, !isOpening, selected.contains(where: \.showsLyrics) { return }

        let usable = selected.filter { lyrics == .timed || !$0.showsLyrics }
        let fits = usable.isEmpty ? isStandIn : usable.contains(current)
        guard isChangeDue || !fits else { return }
        isChangeDue = false
        isStandIn = usable.isEmpty
        if isStandIn {
            let others = ListeningScreen.allCases.filter { !$0.showsLyrics && $0 != current }
            current = others.randomElement() ?? .cover
        } else {
            current = Self.next(after: lastPicked, in: usable)
            lastPicked = current
        }
    }

    private static func next(after last: ListeningScreen?, in usable: Set<ListeningScreen>) -> ListeningScreen {
        let all = ListeningScreen.allCases
        let start = last.flatMap(all.firstIndex).map { $0 + 1 } ?? 0
        return (all[start...] + all[..<start]).first(where: usable.contains) ?? .cover
    }
}
