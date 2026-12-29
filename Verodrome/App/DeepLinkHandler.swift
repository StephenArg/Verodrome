import Foundation
import VerodromeKit

@MainActor
enum DeepLinkHandler {
    /// Links opened before there is a library or a player to use, which is every link that
    /// starts the app.
    private static var waiting: [URL] = []
    private static var isReady = false

    static func open(_ url: URL) {
        guard isReady else {
            waiting.append(url)
            return
        }
        // The router belongs to `RootLaunchView`, which hears this.
        NotificationCenter.default.post(name: .verodromeOpenURL, object: url)
    }

    static func launchDidFinish() {
        isReady = true
        let urls = waiting
        waiting = []
        urls.forEach(open)
    }

    static func handle(_ url: URL, router: AppRouter, player: PlayerViewModel) async {
        guard router.launchPhase == .main else { return }
        switch DeepLinkRouter.parse(url) {
        case .play(let query):
            playMatching(query: query, player: player)
        case .search(let query):
            router.searchRequest = query
            router.show(.search)
        case .navigate(let destination):
            if let section = RootTabItem(rawValue: destination) { router.show(section) }
        case .unknown:
            break
        }
    }

    /// `query` is a song's id, or something in its title or artist.
    private static func playMatching(query: String, player: PlayerViewModel) {
        guard let context = VerodromeKit.shared.storage?.mainContext else { return }
        let matches: [Song]
        if let song = LibraryScope.shared.accountKeys.lazy
            .compactMap({ VerodromeKit.shared.song(playableId: ScopedID.make(query, account: $0)) }).first {
            matches = [song]
        } else {
            matches = (try? LibraryNameMatch.songs(matching: query, in: context)) ?? []
        }
        let items = CollectionSongs.shown(matches).map(QueueItem.from)
        guard !items.isEmpty else {
            ActionToast.show("Couldn’t find “\(query)”")
            return
        }
        player.play(items: items, startAt: 0, origin: .song(items[0].title))
    }
}

extension Notification.Name {
    static let verodromeOpenURL = Notification.Name("verodromeOpenURL")
}
