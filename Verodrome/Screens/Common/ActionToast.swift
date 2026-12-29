import SwiftUI
import UIKit
import VerodromeKit

/// Small bottom confirmation for like / queue / playlist actions. Hosted in its own
/// window so it appears above the player and queue sheets.
@MainActor
enum ActionToast {
    static func show(_ message: String) {
        Haptics.impact()
        ActionToastCenter.shared.show(message)
    }

    static func songLiked(_ liked: Bool) {
        show(liked ? "Liked" : "Unliked")
    }

    static func addedToQueue() {
        show("Added to Queue")
    }

    static func addedToPlaylist(_ name: String? = nil) {
        if let name, !name.isEmpty {
            show("Added to \(name)")
        } else {
            show("Added to Playlist")
        }
    }

    static func startRadio(_ result: StartRadioResult) {
        switch result {
        case .started(let songCount):
            show("Started Radio - \(songCount) songs")
        case .noSimilarSongs:
            show("No similar songs found")
        case .unavailable, .failed:
            show("Couldn't start radio")
        }
    }

    /// Opens the player with a loading state, fetches similar songs, plays them, and toasts.
    @discardableResult
    static func startRadio(
        song: Song,
        player: PlayerViewModel,
        router: AppRouter
    ) async -> StartRadioResult {
        await startRadio(seed: QueueItem.from(song), player: player, router: router)
    }

    /// Opens the player with a loading state, fetches similar songs, plays them, and toasts.
    @discardableResult
    static func startRadio(
        seed: QueueItem,
        player: PlayerViewModel,
        router: AppRouter
    ) async -> StartRadioResult {
        guard !player.isStartingRadio else { return .unavailable }

        player.beginStartingRadio()
        router.openPlayer()
        defer { player.endStartingRadio() }

        // The seed leads the radio queue. When it is already playing it keeps playing
        // while similar songs load, then the queue moves on to the first of them rather
        // than replaying it. Checked before the load, which can outlast a song's end.
        let seedIsPlaying = player.currentItem?.id == seed.id
        let outcome = await LibraryActions.shared.prepareRadioQueue(seed: seed)
        let result = StartRadioResult(outcome)
        if case .ready(let items) = outcome {
            player.play(
                items: items,
                startAt: seedIsPlaying ? 1 : 0,
                shuffle: false,
                radioSeedTitle: seed.title,
                origin: .song(seed.title)
            )
        }
        startRadio(result)
        return result
    }

    /// Toggles favorite and confirms with Liked / Unliked, or says that it didn't work.
    static func toggleFavorite(song: Song) async {
        await toggleFavorite(liking: !song.isFavorite) {
            try await LibraryActions.shared.toggleFavorite(song: song)
        }
    }

    static func toggleFavorite(album: Album) async {
        await toggleFavorite(liking: !album.isFavorite) {
            try await LibraryActions.shared.toggleFavorite(album: album)
        }
    }

    private static func toggleFavorite(liking: Bool, _ toggle: () async throws -> Void) async {
        do {
            try await toggle()
            songLiked(liking)
        } catch {
            show(liking ? "Couldn't like it" : "Couldn't unlike it")
            await EventLogger.shared.warning("library", "Couldn't change a favorite: \(error.localizedDescription)")
        }
    }

    /// Adds songs to a playlist and says how it went. A playlist holds songs of its own
    /// account only, so in a mixed library some of them may have to be left out.
    static func add(_ songs: [Song], to playlist: Playlist) async {
        let name = playlist.name
        let fitting = songs.filter { $0.accountKey == playlist.accountKey }
        do {
            guard !fitting.isEmpty else { throw PlaylistEditError.otherAccount }
            try await LibraryActions.shared.addSongs(fitting, to: playlist)
            if fitting.count == songs.count {
                addedToPlaylist(name)
            } else {
                show("Added \(fitting.count) of \(songs.count) songs to \(name)")
            }
        } catch {
            let isRejected = LibraryActions.shared.notePlaylistEditRejected(playlist, error: error)
            show(isRejected ? "\(name) can't be edited" : "Couldn't add to \(name)")
            await EventLogger.shared.warning("library", "Couldn't add to playlist “\(name)”: \(error.localizedDescription)")
        }
    }

    /// Makes the song a favorite and confirms with Liked. Unlike a toggle, a second tap that
    /// lands before the button has changed doesn't take it back.
    static func addFavorite(song: Song) async {
        guard !song.isFavorite else { return }
        await toggleFavorite(song: song)
    }
}

@MainActor
private final class ActionToastCenter {
    static let shared = ActionToastCenter()

    private var window: PassthroughWindow?
    private var host: UIHostingController<ActionToastBanner>?
    private var hideTask: Task<Void, Never>?

    func show(_ message: String) {
        hideTask?.cancel()
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first
        else { return }

        let banner = ActionToastBanner(message: message, visible: true)
        if let host {
            host.rootView = banner
        } else {
            let host = UIHostingController(rootView: banner)
            host.view.backgroundColor = .clear
            let window = PassthroughWindow(windowScene: scene)
            window.windowLevel = .alert + 1
            window.rootViewController = host
            window.isHidden = false
            self.host = host
            self.window = window
        }
        window?.isHidden = false

        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard !Task.isCancelled, let self else { return }
            self.host?.rootView = ActionToastBanner(message: message, visible: false)
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self.window?.isHidden = true
        }
    }
}

private struct ActionToastBanner: View {
    let message: String
    var visible: Bool
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// Clear of the bottom chrome under it: the tab row and card on iPhone, the
    /// floating card alone on iPad.
    private var bottomClearance: CGFloat {
        horizontalSizeClass == .regular
            ? VerodromeTheme.miniPlayerHeight + 20
            : RootBottomBar.heightWithPlayer + 12
    }

    var body: some View {
        VStack {
            Spacer()
            Text(message)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .background(.ultraThinMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
                .opacity(visible ? 1 : 0)
                .offset(y: visible ? 0 : 12)
                .animation(.easeOut(duration: 0.22), value: visible)
                // Sit above the mini player when it is showing; still fine in the
                // full-player sheet where that chrome is hidden.
                .padding(.bottom, bottomClearance)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// Forwards every touch so an overlay (toast, loading badge) never blocks the controls underneath.
final class PassthroughWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }
}
