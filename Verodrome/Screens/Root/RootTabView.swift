import SwiftUI
import VerodromeKit

struct RootTabView: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var router: AppRouter
    /// Shared with `RootSplitView` through `MainContainerView`, so the open tab is
    /// still open after the layout changes. Only read when this view is created.
    @Binding var section: RootTabItem
    @State private var selection: RootTabItem
    /// Measured height of the bottom bar, which every tab keeps clear at its foot.
    @State private var barHeight: CGFloat = RootBottomBar.tabRowHeight
    @State private var keyboardCoversBar = false

    init(section: Binding<RootTabItem>) {
        _section = section
        _selection = State(initialValue: section.wrappedValue)
    }

    var body: some View {
        tabRoot
            .onAppear { ensureValidSelection() }
            .onChange(of: settings.enabledRootTabs) { _, _ in
                ensureValidSelection()
            }
            .onChange(of: selection) { _, tab in
                PerfTrace.event("Tab.select", details: tab.rawValue)
                section = tab
            }
            .onChange(of: router.requestedSection, initial: true) { _, requested in
                guard let requested else { return }
                router.requestedSection = nil
                if selection == requested { RootTabReselect.popToRoot() } else { selection = requested }
            }
    }

    @ViewBuilder
    private var tabRoot: some View {
        ZStack(alignment: .bottom) {
            // Keep a stable TabView identity so add/remove/reorder only updates the
            // tab row — NavigationStacks and the selected tab stay put.
            //
            // The TabView still owns the tabs (their state, and `onAppear` on every
            // switch); only its bar is replaced, by `RootBottomBar` below.
            TabView(selection: $selection) {
                ForEach(settings.enabledRootTabs) { tab in
                    tabContent(for: tab)
                        .toolbar(.hidden, for: .tabBar)
                        .tabItem {
                            Label(title(for: tab), systemImage: tab.systemImage)
                        }
                        .tag(tab)
                }
            }
            // A little more than the bar itself, so a list's last row isn't flush
            // against the card.
            .background(RootTabBottomInset(height: barHeight + 8))

            // The spacer gives the bar a frame to sit at the bottom of once that frame
            // stops shrinking for the keyboard; the bar stays put and gets covered, as a
            // system tab bar does. It also fades out, because the keyboard is see-through
            // and the card's color would otherwise glow between the keys.
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                RootBottomBar(
                    tabs: settings.enabledRootTabs,
                    selection: $selection,
                    title: title(for:)
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .opacity(keyboardCoversBar ? 0 : 1)
            .animation(.easeOut(duration: 0.2), value: keyboardCoversBar)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            // A hardware keyboard still posts these, for a strip too short to cover anything.
            guard let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            // The frame is in the coordinates of the screen the keyboard is on, which the
            // notification names. On iPhone Duo that is not always `UIScreen.main`.
            let screen = (note.object as? UIScreen)?.bounds ?? UIScreen.main.bounds
            keyboardCoversBar = frame.minY < screen.maxY && frame.height > 120
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardCoversBar = false
        }
    }

    private func tabContent(for tab: RootTabItem) -> some View {
        NavigationStack {
            RootSectionView(section: tab)
        }
    }

    private func ensureValidSelection() {
        let tabs = settings.enabledRootTabs
        guard !tabs.isEmpty else { return }
        // Only move selection when the active tab was removed; reorder/add keep it.
        if !tabs.contains(selection) {
            selection = tabs[0]
        }
    }

    private func title(for tab: RootTabItem) -> String {
        tab == .home ? account.homeTitle : tab.title
    }
}

/// The first screen of a section, for the tab bar, the sidebar and a link's sheet.
struct RootSectionView: View {
    let section: RootTabItem

    var body: some View {
        switch section {
        case .search:
            SearchView()
        case .home:
            HomeView()
        case .library:
            LibraryHubView()
        case .settings:
            SettingsHostView()
        case .artists:
            ArtistsView()
        case .albums:
            AlbumsView()
        case .songs:
            SongsView()
        case .genres:
            GenresView()
        case .playlists:
            PlaylistsView()
        case .podcasts:
            PodcastsView()
        case .radios:
            RadiosView()
        case .downloads:
            DownloadsView()
        case .directories:
            DirectoriesView()
        case .favorites:
            FavoritesView()
        case .shared:
            SharedView()
        }
    }
}
