import SwiftUI
import UIKit
import VerodromeKit

/// Bottom chrome on iPhone: the now-playing card resting on a flat row of tabs.
///
/// There is no bar behind it. The page fades out underneath through a scrim, so lists
/// run under the card instead of stopping at a boxed-in edge.
struct RootBottomBar: View {
    let tabs: [RootTabItem]
    @Binding var selection: RootTabItem
    let title: (RootTabItem) -> String

    @EnvironmentObject private var nowPlaying: NowPlayingModel

    /// Height of the tab row alone, for layout that has to guess before it is measured.
    static let tabRowHeight: CGFloat = 58
    /// Tab row plus the now-playing card, measured from the bottom safe area.
    static let heightWithPlayer: CGFloat = tabRowHeight + MiniPlayerBar.minHeight
    /// Side margin of the tab row. The tabs share what is left, so a wider margin also
    /// draws them a little closer together.
    private static let tabRowInset: CGFloat = 20
    /// How far above the card the page starts to fade.
    private static let scrimLead: CGFloat = 28

    var body: some View {
        VStack(spacing: 0) {
            QueueResumeSlot()
                .padding(.horizontal, 8)

            if nowPlaying.currentItem != nil {
                MiniPlayerBar()
                    .padding(.horizontal, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            HStack(alignment: .top, spacing: 0) {
                ForEach(tabs) { tab in
                    RootTabButton(
                        tab: tab,
                        title: title(tab),
                        isSelected: tab == selection
                    ) {
                        select(tab)
                    }
                }
            }
            .padding(.top, 10)
            // Keeps the outer tabs, and their labels, off the screen edges.
            .padding(.horizontal, Self.tabRowInset)
            .frame(height: Self.tabRowHeight, alignment: .top)
        }
        .background(alignment: .bottom) { scrim }
        .animation(.spring(response: 0.42, dampingFraction: 0.84), value: nowPlaying.currentItem == nil)
    }

    private var scrim: some View {
        let page = VerodromeTheme.background
        return LinearGradient(
            stops: [
                .init(color: page.opacity(0), location: 0),
                .init(color: page.opacity(0.88), location: 0.3),
                .init(color: page.opacity(0.97), location: 0.6),
                .init(color: page, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .padding(.top, -Self.scrimLead)
        .ignoresSafeArea(edges: .bottom)
        // Rows showing through the fade above the card stay tappable.
        .allowsHitTesting(false)
    }

    private func select(_ tab: RootTabItem) {
        if tab == selection {
            // The system tab bar did this on a second tap; keep it now that the bar is ours.
            RootTabReselect.popToRootOrScrollToTop()
        } else {
            selection = tab
        }
    }
}

// MARK: - Tab button

private struct RootTabButton: View {
    let tab: RootTabItem
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: isSelected ? tab.systemImage : tab.outlineSystemImage)
                    // Symbols with no filled twin (search, songs) still need to read as
                    // selected, so weight carries it for every tab.
                    .font(.system(size: 22, weight: isSelected ? .semibold : .regular))
                    .frame(height: 26)

                Text(title)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(RootTabPressStyle())
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        // The labels are a fixed size, like a system tab bar's; this is how larger text
        // sizes still get to read them.
        .accessibilityShowsLargeContentViewer {
            Label(title, systemImage: tab.systemImage)
        }
    }
}

/// A quick squeeze under the finger, so a tab answers the touch before the screen changes.
private struct RootTabPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .animation(.spring(response: 0.24, dampingFraction: 0.62), value: configuration.isPressed)
    }
}

private extension RootTabItem {
    /// Outline twin of `systemImage`, drawn while the tab is not selected. Symbols with
    /// no outline form keep the one they have.
    var outlineSystemImage: String { Self.outlineNames[self] ?? systemImage }

    private static let outlineNames: [RootTabItem: String] = {
        var names: [RootTabItem: String] = [:]
        for tab in allCases {
            let outline = tab.systemImage.replacingOccurrences(of: ".fill", with: "")
            if outline != tab.systemImage, UIImage(systemName: outline) != nil {
                names[tab] = outline
            }
        }
        return names
    }()
}

// MARK: - Room for the bar under every tab

/// Keeps the bar's height clear at the foot of every tab, including pushed screens.
///
/// It is set on the tab controller as UIKit safe area because that is the only kind that
/// reaches everything. A SwiftUI `safeAreaInset`, around the TabView or around each stack
/// inside it, stops short of the UIKit lists (Home, the library tables), and their last
/// rows end up under the bar.
struct RootTabBottomInset: UIViewRepresentable {
    let height: CGFloat

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ probe: Probe, context: Context) {
        probe.height = height
        probe.apply()
    }

    final class Probe: UIView {
        var height: CGFloat = 0
        /// The tab controller can join the window a beat after this view does.
        private var retriesLeft = 20

        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        func apply() {
            guard let window else { return }
            guard let root = window.rootViewController,
                  let tabs = RootTabLookup.firstDescendant(of: UITabBarController.self, in: root)
            else {
                guard retriesLeft > 0 else { return }
                retriesLeft -= 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.apply() }
                return
            }
            guard tabs.additionalSafeAreaInsets.bottom != height else { return }
            tabs.additionalSafeAreaInsets.bottom = height
        }
    }
}

// MARK: - Second tap on the selected tab

/// Tapping the tab you are already on goes back to its first screen, or scrolls that
/// screen to the top when it is already showing.
///
/// The stacks are driven through UIKit rather than a bound path because most screens
/// push with destination links, which a path cannot pop.
@MainActor
enum RootTabReselect {
    static func popToRoot() {
        selectedStack()?.popToRootViewController(animated: true)
    }

    static func popToRootOrScrollToTop() {
        guard let stack = selectedStack() else { return }
        if stack.viewControllers.count > 1 {
            popToRoot()
        } else if let scrollView = firstScrollView(in: stack.topViewController?.view) {
            let top = CGPoint(x: scrollView.contentOffset.x, y: -scrollView.adjustedContentInset.top)
            scrollView.setContentOffset(top, animated: true)
        }
    }

    private static func selectedStack() -> UINavigationController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let root = scene?.windows.first(where: \.isKeyWindow)?.rootViewController,
              let tabs = RootTabLookup.firstDescendant(of: UITabBarController.self, in: root),
              let selected = tabs.selectedViewController
        else { return nil }
        return RootTabLookup.firstDescendant(of: UINavigationController.self, in: selected)
    }

    private static func firstScrollView(in view: UIView?) -> UIScrollView? {
        guard let view else { return nil }
        if let scrollView = view as? UIScrollView { return scrollView }
        for subview in view.subviews {
            if let scrollView = firstScrollView(in: subview) { return scrollView }
        }
        return nil
    }
}

/// Finds the UIKit controllers behind the SwiftUI `TabView`.
@MainActor
enum RootTabLookup {
    static func firstDescendant<Controller: UIViewController>(
        of type: Controller.Type,
        in controller: UIViewController
    ) -> Controller? {
        if let match = controller as? Controller { return match }
        for child in controller.children {
            if let match = firstDescendant(of: type, in: child) { return match }
        }
        return nil
    }
}
