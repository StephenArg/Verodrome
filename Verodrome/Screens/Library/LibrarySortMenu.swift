import SwiftUI
import UIKit
import VerodromeKit

/// Trailing toolbar control for picking a library list's ordering.
///
/// Backed by a UIKit `UIMenu` rather than SwiftUI `Menu`. The library screens rebuild
/// their toolbars whenever the list model refreshes (head page → full page, sync, …);
/// SwiftUI recreates an open menu on every pass and the labels pulse. UIKit only
/// replaces the menu when the selection or filter actually changes.
struct LibrarySortMenu: View {
    @EnvironmentObject private var settings: SettingsStore

    @Binding var selection: LibrarySortOption
    let options: [LibrarySortOption]
    /// Songs-only. When set, a second section toggles a downloaded-only filter.
    var downloadedOnly: Binding<Bool>? = nil
    /// Artists-only. When set with options, a second section picks a credited role.
    var artistRole: Binding<ArtistRoleFilter>? = nil
    var artistRoleOptions: [ArtistRoleFilter] = []
    /// For screens that tint their toolbar, which doesn't reach this UIKit button on its
    /// own. Nil keeps the inherited tint.
    var tint: Color? = nil
    /// The library lists use the filters glyph from the Library tab; a sort-only menu
    /// (a playlist's songs) keeps the arrows.
    var symbolName: String = "slider.horizontal.3"

    var body: some View {
        LibrarySortMenuButton(
            selection: selection,
            options: options,
            downloadedOnly: downloadedOnly?.wrappedValue,
            artistRole: artistRole.map { $0.wrappedValue.effective(in: artistRoleOptions) },
            artistRoleOptions: artistRole == nil ? [] : artistRoleOptions,
            tint: tint,
            symbolName: symbolName,
            onSelect: { option in
                selection = option
                settings.save()
            },
            onToggleDownloaded: downloadedOnly.map { binding in
                {
                    binding.wrappedValue.toggle()
                    settings.save()
                }
            },
            onSelectRole: artistRole.map { binding in
                { role in
                    binding.wrappedValue = role
                    settings.save()
                }
            }
        )
        .frame(width: 44, height: 44)
        .accessibilityLabel(Self.accessibilityLabel(for: symbolName))
    }

    static let sortOnlySymbol = "arrow.up.arrow.down"

    static func accessibilityLabel(for symbolName: String) -> String {
        symbolName == sortOnlySymbol ? "Sort" : "Sort and Filter"
    }
}

private struct LibrarySortMenuButton: UIViewRepresentable {
    let selection: LibrarySortOption
    let options: [LibrarySortOption]
    let downloadedOnly: Bool?
    let artistRole: ArtistRoleFilter?
    let artistRoleOptions: [ArtistRoleFilter]
    let tint: Color?
    let symbolName: String
    let onSelect: (LibrarySortOption) -> Void
    let onToggleDownloaded: (() -> Void)?
    let onSelectRole: ((ArtistRoleFilter) -> Void)?

    final class Coordinator {
        var selection: LibrarySortOption
        var options: [LibrarySortOption]
        var downloadedOnly: Bool?
        var artistRole: ArtistRoleFilter?
        var artistRoleOptions: [ArtistRoleFilter] = []
        var onSelect: (LibrarySortOption) -> Void
        var onToggleDownloaded: (() -> Void)?
        var onSelectRole: ((ArtistRoleFilter) -> Void)?
        /// Avoid rebuilding `button.menu` when the representable is refreshed for an
        /// unrelated parent render — replacing a presented menu is what pulses the text.
        var menuIdentity: String = ""

        init(
            selection: LibrarySortOption,
            options: [LibrarySortOption],
            downloadedOnly: Bool?,
            onSelect: @escaping (LibrarySortOption) -> Void,
            onToggleDownloaded: (() -> Void)?
        ) {
            self.selection = selection
            self.options = options
            self.downloadedOnly = downloadedOnly
            self.onSelect = onSelect
            self.onToggleDownloaded = onToggleDownloaded
        }

        func identity() -> String {
            "\(selection.rawValue)|\(options.map(\.rawValue).joined(separator: ","))|\(downloadedOnly.map(String.init(describing:)) ?? "-")"
                + "|\(artistRole?.rawValue ?? "-")|\(artistRoleOptions.map(\.rawValue).joined(separator: ","))"
        }

        func makeMenu() -> UIMenu {
            var children: [UIMenuElement] = options.map { option in
                UIAction(
                    title: option.displayName,
                    state: option == selection ? .on : .off
                ) { [weak self] _ in
                    self?.onSelect(option)
                }
            }
            if let onToggleDownloaded, let downloadedOnly {
                let downloaded = UIAction(
                    title: "Downloaded",
                    state: downloadedOnly ? .on : .off
                ) { [weak self] _ in
                    self?.onToggleDownloaded?()
                }
                children.append(UIMenu(options: .displayInline, children: [downloaded]))
            }
            if let artistRole, !artistRoleOptions.isEmpty, onSelectRole != nil {
                let roles = artistRoleOptions.map { role in
                    UIAction(
                        title: role.displayName,
                        state: role == artistRole ? .on : .off
                    ) { [weak self] _ in
                        self?.onSelectRole?(role)
                    }
                }
                children.append(UIMenu(options: .displayInline, children: roles))
            }
            return UIMenu(children: children)
        }
    }

    func makeCoordinator() -> Coordinator {
        let coordinator = Coordinator(
            selection: selection,
            options: options,
            downloadedOnly: downloadedOnly,
            onSelect: onSelect,
            onToggleDownloaded: onToggleDownloaded
        )
        coordinator.artistRole = artistRole
        coordinator.artistRoleOptions = artistRoleOptions
        coordinator.onSelectRole = onSelectRole
        return coordinator
    }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        let config = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
        button.setImage(UIImage(systemName: symbolName, withConfiguration: config), for: .normal)
        button.showsMenuAsPrimaryAction = true
        button.accessibilityLabel = LibrarySortMenu.accessibilityLabel(for: symbolName)
        button.tintColor = tint.map(UIColor.init)
        context.coordinator.menuIdentity = context.coordinator.identity()
        button.menu = context.coordinator.makeMenu()
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.selection = selection
        coordinator.options = options
        coordinator.downloadedOnly = downloadedOnly
        coordinator.onSelect = onSelect
        coordinator.onToggleDownloaded = onToggleDownloaded
        coordinator.artistRole = artistRole
        coordinator.artistRoleOptions = artistRoleOptions
        coordinator.onSelectRole = onSelectRole
        button.tintColor = tint.map(UIColor.init)

        let identity = coordinator.identity()
        guard identity != coordinator.menuIdentity else { return }
        coordinator.menuIdentity = identity
        button.menu = coordinator.makeMenu()
    }
}
