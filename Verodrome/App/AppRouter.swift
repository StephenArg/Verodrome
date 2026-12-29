import SwiftUI
import VerodromeKit

enum LaunchPhase: Equatable {
    /// Before the stored account has been checked. Starting on `.login` instead showed
    /// the sign-in form for a moment on every launch, logged in or not.
    case loading
    case login
    case syncing
    case main
}

enum PlayerDestination: Hashable {
    case album(String)
    case artist(String)
}

@MainActor
final class AppRouter: ObservableObject {
    /// A section a link asked for, until the tab bar or the sidebar has gone to it.
    @Published var requestedSection: RootTabItem?
    /// The same for a section that isn't in either, which opens in a sheet.
    @Published var sectionInSheet: RootTabItem?
    /// What a link asked to search for, until the search screen has picked it up.
    @Published var searchRequest: String?
    @Published var launchPhase: LaunchPhase = .loading
    @Published var showFullPlayer = false
    /// Destinations pushed on the full player (artist name, album title, …).
    @Published var playerDestinations: [PlayerDestination] = []
    /// Bumped on every `openPlayer()` so a stuck `showFullPlayer == true` still retries.
    @Published var playerOpenGeneration = 0

    func resolveLaunchPhase(isLoggedIn: Bool, isLibrarySynced: Bool = true, isSyncing: Bool = false) {
        // Library sync runs in the background; never block the UI on `.syncing`.
        _ = (isLibrarySynced, isSyncing)
        launchPhase = isLoggedIn ? .main : .login
    }

    /// Brings up the full player, however it was asked for — the mini bar, or a shuffle
    /// button that wants to show the user what it just queued up.
    func openPlayer() {
        // Pop first so Play / Shuffle from an artist or album opened *inside*
        // the player returns to now playing instead of staying on that detail.
        playerDestinations = []
        // Next turn so a first-time present isn't cancelled by `play()` inserting
        // the mini player in the same transaction.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.showFullPlayer = true
            self.playerOpenGeneration += 1
        }
    }

    func pushPlayer(_ destination: PlayerDestination) {
        var next = playerDestinations
        next.append(destination)
        playerDestinations = next
    }

    /// Goes to a section, from wherever the app is.
    func show(_ section: RootTabItem) {
        showFullPlayer = false
        playerDestinations = []
        sectionInSheet = nil
        if SettingsStore.shared.enabledRootTabs.contains(section) {
            requestedSection = section
        } else {
            sectionInSheet = section
        }
    }
}
