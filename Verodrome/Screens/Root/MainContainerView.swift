import SwiftUI
import UIKit
import VerodromeKit

struct MainContainerView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @EnvironmentObject private var router: AppRouter
    /// The open section, held here so it survives the swap between the tab layout and
    /// the split layout: an iPhone Duo opening or closing, or an iPad window resized
    /// across the compact/regular line. Both layouts start from it, as before, on Home.
    @State private var section: RootTabItem = .home

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if horizontalSizeClass == .regular {
                    RootSplitView(section: $section)
                        .environment(\.floatingPlayerHeight, VerodromeTheme.miniPlayerHeight + 16)
                } else {
                    RootTabView(section: $section)
                }
            }

            // iPhone: the now-playing card is part of `RootTabView`'s bottom bar.
            // iPad: there is no tab row, so the card floats over the split view.
            if horizontalSizeClass == .regular {
                MiniPlayerContainerView()
                    .padding(.horizontal, 16)
            }
        }
        .background(PopupPlayerPresentation())
        .sheet(item: $router.sectionInSheet) { section in
            NavigationStack {
                RootSectionView(section: section)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { router.sectionInSheet = nil }
                        }
                    }
            }
        }
        .onChange(of: horizontalSizeClass) { _, _ in
            Self.refreshSupportedOrientations()
        }
        .onChange(of: verticalSizeClass) { _, _ in
            Self.refreshSupportedOrientations()
        }
        .task {
            // Settled here rather than in the menus that need it: a context menu's
            // contents are built synchronously, so they can't wait on a round trip to
            // find out whether this server shares at all.
            await ShareActions.shared.capabilities()
        }
        .onReceive(NotificationCenter.default.publisher(for: .accountChanged)) { _ in
            // Sharing is a property of the server and the account's permissions on it.
            ShareActions.shared.reset()
            Task { await ShareActions.shared.capabilities() }
        }
    }

    /// iPhone orientation support depends on the window's size classes (see
    /// `AppDelegate`), so ask UIKit to read it again when they change. An iPhone Duo
    /// folded while turned sideways then goes back to portrait. iPad supports every
    /// orientation whatever its size, so there is nothing to refresh there.
    private static func refreshSupportedOrientations() {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return }
        for case let windowScene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in windowScene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }
}

private struct FloatingPlayerHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// How much of a screen's foot the floating mini player covers on iPad. Lists scroll
    /// past it; a screen with something fixed down there has to leave this much room. Zero
    /// on iPhone, where the bottom bar is part of the safe area.
    var floatingPlayerHeight: CGFloat {
        get { self[FloatingPlayerHeightKey.self] }
        set { self[FloatingPlayerHeightKey.self] = newValue }
    }
}
