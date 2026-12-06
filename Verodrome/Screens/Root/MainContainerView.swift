import SwiftUI
import VerodromeKit

struct MainContainerView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var router: AppRouter

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if horizontalSizeClass == .regular {
                    RootSplitView()
                } else {
                    RootTabView()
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
}
