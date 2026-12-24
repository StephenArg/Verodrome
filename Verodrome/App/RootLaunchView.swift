import SwiftUI
import SwiftData
import VerodromeKit

struct RootLaunchView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var librarySync: LibrarySyncCoordinator
    @EnvironmentObject private var player: PlayerViewModel
    @StateObject private var router = AppRouter()
    @State private var showsCurtain = !LaunchProgress.shared.isOver

    var body: some View {
        ZStack {
            screen
                .accessibilityHidden(showsCurtain)
            if showsCurtain {
                LaunchCurtain(
                    isAnimated: settings.launchAnimationEnabled,
                    waitsForHome: account.isLoggedIn && settings.enabledRootTabs.contains(.home)
                ) {
                    withAnimation(.easeInOut(duration: 0.35)) { showsCurtain = false }
                }
                .transition(
                    reduceMotion || !settings.launchAnimationEnabled
                        ? .opacity : .opacity.combined(with: .scale(scale: 1.06))
                )
                .zIndex(1)
            }
        }
    }

    private var screen: some View {
        Group {
            switch router.launchPhase {
            case .loading:
                VerodromeTheme.background.ignoresSafeArea()
            case .login:
                LoginView()
            case .syncing, .main:
                // `.syncing` is unused for gating; sync runs in-background with a banner.
                MainContainerView()
                    .environmentObject(router)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: router.launchPhase)
        .onAppear {
            if account.isLoggedIn {
                PreviewSeeder.purgeDemoDataIfNeeded(in: modelContext)
            } else {
                PreviewSeeder.seedIfNeeded(in: modelContext)
            }
            refreshLaunchPhase()
        }
        .onChange(of: account.isLoggedIn) { _, loggedIn in
            if loggedIn {
                PreviewSeeder.purgeDemoDataIfNeeded(in: modelContext)
            }
            refreshLaunchPhase()
        }
        .onReceive(NotificationCenter.default.publisher(for: .librarySynced)) { _ in
            settings.isLibrarySynced = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .verodromeOpenURL)) { note in
            guard let url = note.object as? URL else { return }
            Task { await DeepLinkHandler.handle(url, router: router, player: player) }
        }
    }

    private func refreshLaunchPhase() {
        // Leaving the launch check for the app happens before the first frame settles,
        // so it shouldn't fade in like a screen change: open as if it had been there.
        // Every other switch — to sign-in, sign-out, a new login — keeps the fade.
        let opensApp = router.launchPhase == .loading && account.isLoggedIn
        var transaction = Transaction()
        transaction.disablesAnimations = opensApp
        withTransaction(transaction) {
            router.resolveLaunchPhase(isLoggedIn: account.isLoggedIn)
        }
    }
}
