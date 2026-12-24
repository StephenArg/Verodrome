import SwiftUI
import UIKit
import VerodromeKit

/// A row that the indexed table can render. Section keys are precomputed at map time
/// so `String.sectionInitial` (an ICU `folding` call) doesn't re-run on every regroup.
protocol LibraryRow: Identifiable, Sendable, Hashable where ID == String {
    var sectionKey: String { get }
    var title: String { get }
    var subtitle: String { get }
    var artworkToken: String? { get }
    var symbol: String { get }
    var trailingText: String? { get }
    /// A 0–5 star rating drawn in place of `trailingText`, so the filled stars can carry
    /// the tint colour instead of being flattened into a plain string.
    var trailingRating: Int? { get }
    /// Local lyrics scan marked this song explicit.
    var isExplicit: Bool { get }
    /// Drawn as a heart in front of the subtitle.
    var isFavorite: Bool { get }
    /// Drawn as a gear in front of the subtitle, the way Music marks rule-built playlists.
    var isSmartPlaylist: Bool { get }
    /// Player identity, for rows that represent something playable. Distinct from
    /// `id`, which is the compound library id and never matches a queue item.
    var playableId: String? { get }
    /// Song remote ids belonging to this row (albums). Empty for artists/genres/…
    /// Used to overlay live download state from `DownloadCenter` without refetching.
    var songRemoteIds: [String] { get }
    /// Tracks already on disk when the snapshot was built.
    var downloadedSongIds: Set<String> { get }
    /// Server track count when known — denominator for partial vs full downloads.
    var trackTotal: Int { get }
}

extension LibraryRow {
    var trailingRating: Int? { nil }
    var isExplicit: Bool { false }
    var isFavorite: Bool { false }
    var isSmartPlaylist: Bool { false }
    var playableId: String? { nil }
    var songRemoteIds: [String] { [] }
    var downloadedSongIds: Set<String> { [] }
    var trackTotal: Int { 0 }
}

struct LibraryRowSection<Item: LibraryRow>: Identifiable, Sendable, Hashable {
    let letter: String
    let items: [Item]
    /// False for a trailing group with a spelled-out header (e.g. "Smart Playlists"),
    /// which would stretch the A–Z scrubber to fit its title.
    var showsInIndex = true
    var id: String { letter }

    init(letter: String, items: [Item], showsInIndex: Bool = true) {
        self.letter = letter
        self.items = items
        self.showsInIndex = showsInIndex
    }

    /// This section with one row moved, the way a drag rearranges it.
    func movingRow(from source: Int, to destination: Int) -> LibraryRowSection {
        var items = items
        items.insert(items.remove(at: source), at: destination)
        return LibraryRowSection(letter: letter, items: items, showsInIndex: showsInIndex)
    }
}

/// Concrete row for Artists, Albums, Playlists, Genres and any simple library list.
struct LibraryRowSnapshot: LibraryRow {
    let id: String
    let sectionKey: String
    let title: String
    let subtitle: String
    let artworkToken: String?
    let symbol: String
    let trailingText: String?
    let trailingRating: Int?
    let isExplicit: Bool
    let isFavorite: Bool
    let isSmartPlaylist: Bool
    let playableId: String?
    let songRemoteIds: [String]
    let downloadedSongIds: Set<String>
    let trackTotal: Int

    init(
        id: String,
        sectionKey: String,
        title: String,
        subtitle: String,
        artworkToken: String?,
        symbol: String = "music.note",
        trailingText: String? = nil,
        trailingRating: Int? = nil,
        isExplicit: Bool = false,
        isFavorite: Bool = false,
        isSmartPlaylist: Bool = false,
        playableId: String? = nil,
        songRemoteIds: [String] = [],
        downloadedSongIds: Set<String> = [],
        trackTotal: Int = 0
    ) {
        self.id = id
        self.sectionKey = sectionKey
        self.title = title
        self.subtitle = subtitle
        self.artworkToken = artworkToken
        self.symbol = symbol
        self.trailingText = trailingText
        self.trailingRating = trailingRating
        self.isExplicit = isExplicit
        self.isFavorite = isFavorite
        self.isSmartPlaylist = isSmartPlaylist
        self.playableId = playableId
        self.songRemoteIds = songRemoteIds
        self.downloadedSongIds = downloadedSongIds
        self.trackTotal = trackTotal
    }
}

extension IndexedEntityTableView {
    /// For a list that fills a screen with a large title. SwiftUI sits UIKit views below
    /// the navigation bar, but while a screen slides in, iOS draws the large title inside
    /// the list. In a list that starts below the bar the title is cut off, and only shows
    /// up once the slide is over. The table insets its own rows by the bar's height.
    func reachingUnderNavigationBar() -> some View {
        ignoresSafeArea(.container, edges: .top)
    }
}

/// Fast alphabet-indexed list backed by UITableView. Handles 10k+ rows.
/// Rows cannot host `NavigationLink`; use `onSelect` and drive navigation from SwiftUI
/// via `navigationDestination(item:)`.
struct IndexedEntityTableView<Item: LibraryRow>: UIViewControllerRepresentable {
    @EnvironmentObject private var themeManager: ThemeManager

    let sections: [LibraryRowSection<Item>]
    var playingId: String?
    /// Set while `sections` holds only the first screenful of a two-phase load,
    /// or before that head page has landed at all.
    var isPartial: Bool = false
    /// False when the rows are ordered by something other than title, which makes
    /// letter headers and the A–Z scrubber meaningless.
    var isSectioned: Bool = true
    /// Full A–Z (plus symbols) drawn inactive while `isPartial`. Empty keeps the
    /// scrubber hidden until the complete list lands.
    var placeholderIndexTitles: [String] = []
    /// Bumps when `DownloadCenter` changes so album download badges reconfigure live.
    var downloadRevision: Int = 0
    var onSelect: (Item, [Item]) -> Void
    /// Long-press menu for a row. Nil means no context menu.
    var makeContextMenu: ((Item) -> UIMenu?)?
    /// Non-nil lets a favorite row be long-pressed and dragged among the favorites its
    /// section leads with. Called after the table has moved the row.
    var onMoveFavorite: ((_ from: IndexPath, _ to: IndexPath) -> Void)?
    /// Scrolls away above the first row, so chrome that belongs to the list can leave
    /// with the large title instead of holding height on a screen full of rows.
    var header: AnyView?
    /// Called when the list has finished coming on screen. SwiftUI's `onAppear` runs
    /// before that, while the push is still being set up.
    var onDidAppear: (() -> Void)?

    init(
        sections: [LibraryRowSection<Item>],
        playingId: String? = nil,
        isPartial: Bool = false,
        isSectioned: Bool = true,
        placeholderIndexTitles: [String] = [],
        downloadRevision: Int = 0,
        onSelect: @escaping (Item, [Item]) -> Void,
        makeContextMenu: ((Item) -> UIMenu?)? = nil,
        onMoveFavorite: ((_ from: IndexPath, _ to: IndexPath) -> Void)? = nil,
        header: AnyView? = nil,
        onDidAppear: (() -> Void)? = nil
    ) {
        self.sections = sections
        self.playingId = playingId
        self.isPartial = isPartial
        self.isSectioned = isSectioned
        self.placeholderIndexTitles = placeholderIndexTitles
        self.downloadRevision = downloadRevision
        self.onSelect = onSelect
        self.makeContextMenu = makeContextMenu
        self.onMoveFavorite = onMoveFavorite
        self.header = header
        self.onDidAppear = onDidAppear
    }

    func makeUIViewController(context: Context) -> IndexedEntityTableController<Item> {
        let controller = IndexedEntityTableController<Item>()
        controller.onSelect = onSelect
        controller.makeContextMenu = makeContextMenu
        controller.onMoveFavorite = onMoveFavorite
        controller.onDidAppear = onDidAppear
        return controller
    }

    func updateUIViewController(_ controller: IndexedEntityTableController<Item>, context: Context) {
        controller.onSelect = onSelect
        controller.makeContextMenu = makeContextMenu
        controller.onMoveFavorite = onMoveFavorite
        controller.onDidAppear = onDidAppear
        controller.downloadRevision = downloadRevision
        // Concrete UIColor + generation from ThemeManager — never derive accent from
        // `Color.hexString` (unstable for dynamic colors) or `ThemeManager.shared?`
        // falling back to system blue mid-update.
        controller.accentUIColor = themeManager.accentUIColor
        controller.accentRevision = themeManager.accentGeneration
        controller.setHeader(header)
        controller.apply(
            sections: sections,
            playingId: playingId,
            isPartial: isPartial,
            isSectioned: isSectioned,
            placeholderIndexTitles: placeholderIndexTitles
        )
    }
}

@MainActor
final class IndexedEntityTableController<Item: LibraryRow>: UIViewController, UITableViewDataSource, UITableViewDelegate, UITableViewDataSourcePrefetching, UITableViewDragDelegate, UITableViewDropDelegate {
    var onSelect: ((Item, [Item]) -> Void)?
    var makeContextMenu: ((Item) -> UIMenu?)?
    var onMoveFavorite: ((IndexPath, IndexPath) -> Void)? {
        // iPhone tables don't start drags unless asked to.
        didSet { tableView.dragInteractionEnabled = onMoveFavorite != nil }
    }
    var onDidAppear: (() -> Void)?
    var downloadRevision = 0
    /// Bumps when `ThemeManager.accentGeneration` changes.
    var accentRevision = 0
    /// Concrete sRGB accent pushed from SwiftUI — cells must not re-resolve tint themselves.
    var accentUIColor: UIColor = ThemeManager.shared?.accentUIColor ?? UIColor(red: 0.25, green: 0.42, blue: 0.98, alpha: 1)

    private let tableView = UITableView(frame: .zero, style: .plain)
    private var sections: [LibraryRowSection<Item>] = []
    private var playingId: String?
    private var isPartial = false
    private var isSectioned = true
    private var placeholderIndexTitles: [String] = []
    private var flatItems: [Item] = []
    private var appliedFingerprint = ""
    private var appliedDownloadRevision = 0
    private var appliedAccentRevision = 0
    private var prefetchTasks: [IndexPath: Task<Void, Never>] = [:]
    private var headerHost: UIHostingController<AnyView>?
    private var headerWidth: CGFloat = 0
    /// The screen in the navigation stack that was told to follow this table.
    private weak var followingScreen: UIViewController?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .verodromeBackground
        tableView.backgroundColor = .verodromeBackground
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.prefetchDataSource = self
        tableView.dragDelegate = self
        tableView.dropDelegate = self
        tableView.dragInteractionEnabled = onMoveFavorite != nil
        tableView.rowHeight = 60
        tableView.register(EntityTableCell.self, forCellReuseIdentifier: EntityTableCell.reuseID)
        tableView.sectionIndexColor = Self.activeIndexColor
        tableView.sectionIndexBackgroundColor = .clear
        tableView.tintColor = accentUIColor
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(retryVisibleArtwork),
            name: .backendAuthenticated,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        letNavigationBarFollowTable()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        // Gone while its screen stays, as when Albums switches to a grid: the bar has to
        // go back to looking for whatever scrolls there now.
        if parent == nil, let screen = followingScreen {
            if screen.contentScrollView(for: .top) === tableView {
                screen.setContentScrollView(nil, for: .top)
            }
            followingScreen = nil
        }
    }

    /// Large titles move into the bar as the list under them scrolls. The bar searches the
    /// screen for that list by itself, and a table wrapped in SwiftUI is easy to miss, so
    /// name it.
    private func letNavigationBarFollowTable() {
        var screen: UIViewController = self
        while let parent = screen.parent, !(parent is UINavigationController) {
            screen = parent
        }
        guard screen.parent is UINavigationController else { return }
        screen.setContentScrollView(tableView, for: .top)
        followingScreen = screen
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onDidAppear?()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        sizeHeaderToFit()
    }

    /// Installs (or updates) the SwiftUI view that scrolls above the first row.
    /// `tableHeaderView` is frame-laid-out, so the hosting view has to be measured by
    /// hand whenever its content or the table's width changes.
    func setHeader(_ header: AnyView?) {
        guard let header else {
            guard let host = headerHost else { return }
            tableView.tableHeaderView = nil
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            headerHost = nil
            headerWidth = 0
            return
        }

        if let host = headerHost {
            host.rootView = header
            // New content can be a different height even at the same width.
            headerWidth = 0
            sizeHeaderToFit()
            return
        }

        let host = UIHostingController(rootView: header)
        host.view.backgroundColor = .clear
        // The header sits inside the scroll view; letting it claim the safe area would
        // pad it by the nav bar's inset on every layout pass.
        host.safeAreaRegions = []
        addChild(host)
        host.didMove(toParent: self)
        headerHost = host
        tableView.tableHeaderView = host.view
        headerWidth = 0
        sizeHeaderToFit()
    }

    private func sizeHeaderToFit() {
        guard let host = headerHost, let headerView = tableView.tableHeaderView else { return }
        let width = tableView.bounds.width
        guard width > 0 else { return }
        let height = host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        guard width != headerWidth || abs(headerView.frame.height - height) > 0.5 else { return }
        headerWidth = width
        headerView.frame = CGRect(x: 0, y: 0, width: width, height: height)
        // Reassigning is what makes the table adopt the new header height.
        tableView.tableHeaderView = headerView
    }

    /// Rows that asked for art before cold-launch login finished never get `willDisplay` again.
    @objc private func retryVisibleArtwork() {
        for case let cell as EntityTableCell in tableView.visibleCells {
            guard let indexPath = tableView.indexPath(for: cell),
                  let item = item(at: indexPath) else { continue }
            cell.beginArtworkLoadIfNeeded(
                token: item.artworkToken,
                symbol: item.symbol,
                priority: .userInitiated
            )
        }
    }

    func apply(
        sections: [LibraryRowSection<Item>],
        playingId: String?,
        isPartial: Bool,
        isSectioned: Bool,
        placeholderIndexTitles: [String]
    ) {
        // Structure alone is not enough: playlist song counts and artwork change without
        // the row ids or list length moving, and those updates have to reach the cells.
        let fingerprint = Self.fingerprint(sections: sections, isSectioned: isSectioned)
        let playingChanged = self.playingId != playingId
        let partialChanged = self.isPartial != isPartial
        let placeholderChanged = self.placeholderIndexTitles != placeholderIndexTitles
        self.playingId = playingId
        self.isPartial = isPartial
        self.isSectioned = isSectioned
        self.placeholderIndexTitles = placeholderIndexTitles

        if fingerprint != appliedFingerprint {
            appliedFingerprint = fingerprint
            appliedDownloadRevision = downloadRevision
            appliedAccentRevision = accentRevision
            self.sections = sections
            flatItems = sections.flatMap(\.items)
            // Padding is reserved per section even where the header itself is empty, so
            // it has to come off with the headers or short lists get unexplained gaps.
            tableView.sectionHeaderTopPadding = showsLetterSections ? 4 : 0
            tableView.sectionIndexColor = sectionIndexColor
            tableView.tintColor = accentUIColor
            cancelAllPrefetchTasks()
            tableView.reloadData()
            return
        }
        // A head page that already held every row leaves the content identical, but
        // letter headers can still appear or disappear with the partial→full flip
        // (single-letter head that turns out to be the whole library). The placeholder
        // A–Z bar also swaps for the real one on that same flip.
        if partialChanged || placeholderChanged {
            appliedDownloadRevision = downloadRevision
            appliedAccentRevision = accentRevision
            tableView.sectionHeaderTopPadding = showsLetterSections ? 4 : 0
            tableView.sectionIndexColor = sectionIndexColor
            tableView.tintColor = accentUIColor
            tableView.reloadData()
            return
        }
        if playingChanged {
            for case let cell as EntityTableCell in tableView.visibleCells {
                guard let indexPath = tableView.indexPath(for: cell),
                      let item = item(at: indexPath) else { continue }
                cell.setPlaying(isPlaying(item), accent: accentUIColor)
            }
        }
        if appliedDownloadRevision != downloadRevision {
            appliedDownloadRevision = downloadRevision
            for case let cell as EntityTableCell in tableView.visibleCells {
                guard let indexPath = tableView.indexPath(for: cell),
                      let item = item(at: indexPath) else { continue }
                cell.setDownloadStatus(Self.downloadStatus(for: item), accent: accentUIColor)
            }
        }
        if appliedAccentRevision != accentRevision {
            appliedAccentRevision = accentRevision
            tableView.tintColor = accentUIColor
            // Stars bake accent into attributed text; download / playing glyphs keep
            // their own tint — reconfigure so a ColorPicker change updates on-screen rows.
            for case let cell as EntityTableCell in tableView.visibleCells {
                guard let indexPath = tableView.indexPath(for: cell),
                      let item = item(at: indexPath) else { continue }
                cell.configure(
                    title: item.title,
                    subtitle: item.subtitle,
                    trailingText: item.trailingText,
                    trailingRating: item.trailingRating,
                    artworkToken: item.artworkToken,
                    symbol: item.symbol,
                    isPlaying: isPlaying(item),
                    downloadStatus: Self.downloadStatus(for: item),
                    isExplicit: item.isExplicit,
                    isFavorite: item.isFavorite,
                    isSmartPlaylist: item.isSmartPlaylist,
                    accent: accentUIColor
                )
            }
        }
    }

    /// Identity, counts, and artwork — everything a library row shows that can change
    /// without the table's shape changing.
    private static func fingerprint(sections: [LibraryRowSection<Item>], isSectioned: Bool) -> String {
        var parts: [String] = [isSectioned ? "1" : "0", String(sections.count)]
        parts.reserveCapacity(sections.count * 8 + 2)
        for section in sections {
            parts.append(section.letter)
            parts.append(String(section.items.count))
            for item in section.items {
                parts.append(item.id)
                parts.append(item.subtitle)
                parts.append(item.artworkToken ?? "")
                parts.append(item.isExplicit ? "E" : "")
            }
        }
        return parts.joined(separator: "|")
    }

    private static func downloadStatus(for item: Item) -> DownloadStatus {
        guard !item.songRemoteIds.isEmpty || item.trackTotal > 0 else { return .none }
        return SongsDownloadSummary(
            songRemoteIds: item.songRemoteIds,
            downloadedIds: item.downloadedSongIds,
            trackTotal: item.trackTotal,
            center: DownloadCenter.shared
        ).status
    }

    private func isPlaying(_ item: Item) -> Bool {
        guard let playingId, let rowId = item.playableId else { return false }
        return rowId == playingId
    }

    private func cancelAllPrefetchTasks() {
        for (_, task) in prefetchTasks { task.cancel() }
        prefetchTasks.removeAll()
    }

    private func item(at indexPath: IndexPath) -> Item? {
        guard sections.indices.contains(indexPath.section),
              sections[indexPath.section].items.indices.contains(indexPath.row) else { return nil }
        return sections[indexPath.section].items[indexPath.row]
    }

    /// Letter grouping only earns its keep on a list too long to scan in one flick.
    /// Below this, both the headers and the A–Z scrubber are clutter.
    private static var letterSectionRowThreshold: Int { 100 }

    private static var activeIndexColor: UIColor { .secondaryLabel }
    private static var inactiveIndexColor: UIColor { .tertiaryLabel }

    private var showsLetterSections: Bool {
        guard isSectioned, flatItems.count >= Self.letterSectionRowThreshold else { return false }
        // A cold-start head page is often one leading letter (e.g. 150 songs under "A").
        // Still show that header so the grouped look arrives with the first rows; a
        // finished list needs more than one letter or the header is just noise.
        return isPartial || sections.count > 1
    }

    /// Full A–Z drawn before the complete list is known, so the scrubber is already
    /// on screen when the real letters replace it.
    private var showsPlaceholderIndex: Bool {
        isPartial && isSectioned && !placeholderIndexTitles.isEmpty
    }

    private var showsActiveIndex: Bool {
        showsLetterSections && !isPartial
    }

    private var showsSectionIndex: Bool { showsPlaceholderIndex || showsActiveIndex }

    private var sectionIndexColor: UIColor {
        showsPlaceholderIndex ? Self.inactiveIndexColor : Self.activeIndexColor
    }

    func numberOfSections(in tableView: UITableView) -> Int {
        // UITableView hides the scrubber when it has no sections; keep one empty
        // bucket so the placeholder A–Z bar can appear before any rows land.
        if sections.isEmpty && showsPlaceholderIndex { return 1 }
        return sections.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard sections.indices.contains(section) else { return 0 }
        return sections[section].items.count
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard showsLetterSections, sections.indices.contains(section) else { return nil }
        return sections[section].letter
    }

    func sectionIndexTitles(for tableView: UITableView) -> [String]? {
        if showsPlaceholderIndex { return placeholderIndexTitles }
        guard showsActiveIndex else { return nil }
        return sections.filter(\.showsInIndex).map(\.letter)
    }

    func tableView(_ tableView: UITableView, sectionForSectionIndexTitle title: String, at index: Int) -> Int {
        // Placeholder letters don't map onto the head page, so leave the scroll
        // where it is until the real scrubber takes over.
        if showsPlaceholderIndex {
            return tableView.indexPathsForVisibleRows?.first?.section ?? 0
        }
        return sections.firstIndex { $0.letter == title } ?? index
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: EntityTableCell.reuseID, for: indexPath) as! EntityTableCell
        let item = sections[indexPath.section].items[indexPath.row]
        // Only pad for the scrubber while it's actually on screen — a permanent -28pt
        // inset made playlist song-count subtitles look truncated early on short lists.
        cell.setReservesSectionIndexSpace(showsSectionIndex)
        cell.configure(
            title: item.title,
            subtitle: item.subtitle,
            trailingText: item.trailingText,
            trailingRating: item.trailingRating,
            artworkToken: item.artworkToken,
            symbol: item.symbol,
            isPlaying: isPlaying(item),
            downloadStatus: Self.downloadStatus(for: item),
            isExplicit: item.isExplicit,
            isFavorite: item.isFavorite,
            isSmartPlaylist: item.isSmartPlaylist,
            accent: accentUIColor
        )
        return cell
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        guard let entityCell = cell as? EntityTableCell,
              let item = item(at: indexPath) else { return }
        entityCell.beginArtworkLoadIfNeeded(token: item.artworkToken, symbol: item.symbol, priority: .userInitiated)
    }

    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        (cell as? EntityTableCell)?.cancelArtworkLoad()
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let item = sections[indexPath.section].items[indexPath.row]
        onSelect?(item, flatItems)
    }

    func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            guard prefetchTasks[indexPath] == nil,
                  let item = item(at: indexPath),
                  let token = item.artworkToken, !token.isEmpty,
                  ArtworkImageCache.shared.image(for: token, size: ArtworkPixelSize.thumbnail) == nil
            else { continue }
            prefetchTasks[indexPath] = Task(priority: .utility) {
                defer { Task { @MainActor in self.prefetchTasks[indexPath] = nil } }
                _ = await VisibleArtworkLoader.load(
                    token: token,
                    size: ArtworkPixelSize.thumbnail,
                    priority: .utility
                )
            }
        }
    }

    func tableView(_ tableView: UITableView, cancelPrefetchingForRowsAt indexPaths: [IndexPath]) {
        for indexPath in indexPaths {
            prefetchTasks[indexPath]?.cancel()
            prefetchTasks[indexPath] = nil
        }
    }

    func tableView(
        _ tableView: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let makeContextMenu, let item = item(at: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            makeContextMenu(item)
        }
    }

    // MARK: - Rearranging favorites

    /// The rows a favorite can be dragged among: the favorites its section leads with.
    private func favoriteRows(in section: Int) -> Range<Int> {
        guard sections.indices.contains(section) else { return 0..<0 }
        let items = sections[section].items
        return 0..<(items.firstIndex { !$0.isFavorite } ?? items.count)
    }

    /// Not while the head page is showing: its favorites are complete, but the move would
    /// land on rows the full load is about to replace.
    private func canMoveFavorite(at indexPath: IndexPath) -> Bool {
        guard onMoveFavorite != nil, !isPartial else { return false }
        let rows = favoriteRows(in: indexPath.section)
        return rows.count > 1 && rows.contains(indexPath.row)
    }

    func tableView(
        _ tableView: UITableView,
        itemsForBeginning session: UIDragSession,
        at indexPath: IndexPath
    ) -> [UIDragItem] {
        guard canMoveFavorite(at: indexPath) else { return [] }
        let dragItem = UIDragItem(itemProvider: NSItemProvider())
        // Where the drag started, so drops can be held to the same run of favorites.
        dragItem.localObject = indexPath
        return [dragItem]
    }

    func tableView(_ tableView: UITableView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool {
        true
    }

    func tableView(
        _ tableView: UITableView,
        dropSessionDidUpdate session: UIDropSession,
        withDestinationIndexPath destinationIndexPath: IndexPath?
    ) -> UITableViewDropProposal {
        guard let source = session.localDragSession?.items.first?.localObject as? IndexPath,
              let destinationIndexPath,
              destinationIndexPath.section == source.section,
              favoriteRows(in: source.section).contains(destinationIndexPath.row) else {
            return UITableViewDropProposal(operation: .forbidden)
        }
        return UITableViewDropProposal(operation: .move, intent: .insertAtDestinationIndexPath)
    }

    /// Local drags are moves, which arrive through `moveRowAt` instead.
    func tableView(_ tableView: UITableView, performDropWith coordinator: UITableViewDropCoordinator) {}

    func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        canMoveFavorite(at: indexPath)
    }

    func tableView(
        _ tableView: UITableView,
        targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath,
        toProposedIndexPath proposedDestinationIndexPath: IndexPath
    ) -> IndexPath {
        let rows = favoriteRows(in: sourceIndexPath.section)
        guard !rows.isEmpty else { return sourceIndexPath }
        let row: Int
        if proposedDestinationIndexPath.section < sourceIndexPath.section {
            row = rows.lowerBound
        } else if proposedDestinationIndexPath.section > sourceIndexPath.section {
            row = rows.upperBound - 1
        } else {
            row = min(max(proposedDestinationIndexPath.row, rows.lowerBound), rows.upperBound - 1)
        }
        return IndexPath(row: row, section: sourceIndexPath.section)
    }

    func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard sourceIndexPath != destinationIndexPath,
              sourceIndexPath.section == destinationIndexPath.section,
              sections.indices.contains(sourceIndexPath.section) else { return }
        sections[sourceIndexPath.section] = sections[sourceIndexPath.section]
            .movingRow(from: sourceIndexPath.row, to: destinationIndexPath.row)
        flatItems = sections.flatMap(\.items)
        // The table already shows the new order; matching the fingerprint keeps the
        // model's identical rows from reloading it when they come back.
        appliedFingerprint = Self.fingerprint(sections: sections, isSectioned: isSectioned)
        onMoveFavorite?(sourceIndexPath, destinationIndexPath)
    }
}

/// Cancel-friendly image fetch for list thumbnails (no global FIFO queue).
enum VisibleArtworkLoader {
    static func load(
        token: String,
        size: Int,
        priority: TaskPriority
    ) async -> UIImage? {
        _ = priority
        if let cached = ArtworkImageCache.shared.image(for: token, size: size) {
            return cached
        }
        if Task.isCancelled { return nil }
        guard let image = await ArtworkResolver.shared.loadImage(
            for: token,
            kind: .album,
            size: size
        ) else { return nil }
        if Task.isCancelled { return nil }
        ArtworkImageCache.shared.store(image, for: token, size: size)
        return image
    }
}

/// Inset letter plus a stroked capsule. A bordered `UILabel` has no padding, and
/// trailing spaces in `" E "` are trimmed, which parks the letter against the right edge.
final class ExplicitBadgeView: UIView {
    private let letter = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        letter.text = "E"
        letter.font = .systemFont(ofSize: 10, weight: .bold)
        letter.textColor = .secondaryLabel
        letter.textAlignment = .center
        letter.translatesAutoresizingMaskIntoConstraints = false
        addSubview(letter)

        layer.cornerRadius = 3
        layer.borderWidth = 1
        applyBorderColor()

        NSLayoutConstraint.activate([
            letter.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            letter.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            letter.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            letter.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])

        isAccessibilityElement = true
        accessibilityLabel = "Explicit"
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: CGSize {
        let letterSize = letter.intrinsicContentSize
        return CGSize(width: letterSize.width + 8, height: letterSize.height + 2)
    }

    func applyBorderColor() {
        layer.borderColor = UIColor.secondaryLabel.cgColor
        letter.textColor = .secondaryLabel
    }
}

final class EntityTableCell: UITableViewCell {
    static let reuseID = "EntityTableCell"

    private let artworkView = UIImageView()
    private let titleLabel = UILabel()
    private let subtitleLabel = UILabel()
    private let trailingLabel = UILabel()
    private let playingView = UIImageView(image: UIImage(systemName: "waveform"))
    private let explicitBadge = ExplicitBadgeView()
    /// Theme accent, like the heart that sets it on the playlist screen.
    private let favoriteView = UIImageView(image: UIImage(systemName: "heart.fill"))
    /// Secondary, so it marks the row without competing with a favorite's heart.
    private let smartView = UIImageView(image: UIImage(systemName: "gearshape.fill"))
    private let downloadView = UIImageView()
    private let downloadSpinner = UIActivityIndicatorView(style: .medium)
    /// Holds the download glyph so it can be collapsed out of the subtitle row when idle —
    /// a zero-width view left in the stack still burns `spacing` and pushes song counts /
    /// artist names off the title's leading edge.
    private let downloadContainer = UIView()
    private var artworkToken: String?
    private var artworkTask: Task<Void, Never>?
    private var downloadWidthConstraint: NSLayoutConstraint?
    private var trailingConstraint: NSLayoutConstraint?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        // Plain-table cells paint `systemBackground`, which would draw white rows across
        // the light-mode page.
        backgroundColor = .verodromeBackground
        artworkView.translatesAutoresizingMaskIntoConstraints = false
        artworkView.contentMode = .scaleAspectFill
        artworkView.clipsToBounds = true
        artworkView.layer.cornerRadius = 8
        artworkView.backgroundColor = .secondarySystemFill

        let subtitleSize = UIFont.preferredFont(forTextStyle: .subheadline).pointSize
        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.numberOfLines = 1
        subtitleLabel.font = .preferredFont(forTextStyle: .subheadline)
        subtitleLabel.textColor = .secondaryLabel
        subtitleLabel.numberOfLines = 1
        trailingLabel.font = .monospacedDigitSystemFont(ofSize: subtitleSize, weight: .regular)
        trailingLabel.textColor = .secondaryLabel
        trailingLabel.setContentHuggingPriority(.required, for: .horizontal)
        trailingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        playingView.isHidden = true
        playingView.contentMode = .scaleAspectFit
        playingView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        playingView.accessibilityLabel = "Now playing"

        explicitBadge.isHidden = true

        for badge in [favoriteView, smartView] {
            badge.contentMode = .scaleAspectFit
            badge.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            badge.setContentHuggingPriority(.required, for: .horizontal)
            badge.setContentCompressionResistancePriority(.required, for: .horizontal)
            badge.isAccessibilityElement = true
            badge.isHidden = true
        }
        favoriteView.accessibilityLabel = "Favorite"
        smartView.accessibilityLabel = "Smart playlist"
        smartView.tintColor = .secondaryLabel

        downloadView.contentMode = .scaleAspectFit
        downloadView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        downloadView.isHidden = true
        downloadSpinner.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
        downloadSpinner.hidesWhenStopped = true
        downloadContainer.isHidden = true

        downloadContainer.addSubview(downloadView)
        downloadContainer.addSubview(downloadSpinner)
        downloadView.translatesAutoresizingMaskIntoConstraints = false
        downloadSpinner.translatesAutoresizingMaskIntoConstraints = false
        let downloadWidth = downloadContainer.widthAnchor.constraint(equalToConstant: 14)
        downloadWidthConstraint = downloadWidth
        NSLayoutConstraint.activate([
            downloadWidth,
            downloadContainer.heightAnchor.constraint(equalToConstant: 14),
            downloadView.centerXAnchor.constraint(equalTo: downloadContainer.centerXAnchor),
            downloadView.centerYAnchor.constraint(equalTo: downloadContainer.centerYAnchor),
            downloadView.widthAnchor.constraint(equalToConstant: 14),
            downloadView.heightAnchor.constraint(equalToConstant: 14),
            downloadSpinner.centerXAnchor.constraint(equalTo: downloadContainer.centerXAnchor),
            downloadSpinner.centerYAnchor.constraint(equalTo: downloadContainer.centerYAnchor)
        ])

        let titleRow = UIStackView(arrangedSubviews: [playingView, titleLabel])
        titleRow.axis = .horizontal
        titleRow.spacing = 5
        titleRow.alignment = .center

        let subtitleRow = UIStackView(arrangedSubviews: [downloadContainer, explicitBadge, favoriteView, smartView, subtitleLabel])
        subtitleRow.axis = .horizontal
        subtitleRow.spacing = 5
        subtitleRow.alignment = .center

        let textStack = UIStackView(arrangedSubviews: [titleRow, subtitleRow])
        textStack.axis = .vertical
        textStack.spacing = 2
        // Fill the row middle so a long title compresses the labels to the real trailing
        // edge instead of an ambiguous spacer stealing width and truncating "12 songs"
        // while empty space remains.
        textStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        subtitleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.lineBreakMode = .byTruncatingTail

        trailingLabel.setContentHuggingPriority(.required, for: .horizontal)
        trailingLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        let hStack = UIStackView(arrangedSubviews: [artworkView, textStack, trailingLabel])
        hStack.translatesAutoresizingMaskIntoConstraints = false
        hStack.axis = .horizontal
        hStack.spacing = 12
        hStack.alignment = .center
        contentView.addSubview(hStack)

        let trailing = hStack.trailingAnchor.constraint(
            equalTo: contentView.trailingAnchor,
            constant: -Self.trailingInsetWithoutIndex
        )
        trailingConstraint = trailing
        NSLayoutConstraint.activate([
            artworkView.widthAnchor.constraint(equalToConstant: 44),
            artworkView.heightAnchor.constraint(equalToConstant: 44),
            playingView.widthAnchor.constraint(equalToConstant: 16),
            playingView.heightAnchor.constraint(equalToConstant: 16),
            hStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            trailing,
            hStack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 8),
            hStack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8)
        ])
    }

    /// Matches typical list margins when the A–Z scrubber is hidden.
    private static var trailingInsetWithoutIndex: CGFloat { 16 }
    /// Extra room so the scrubber doesn't sit on top of the subtitle.
    private static var trailingInsetWithIndex: CGFloat { 28 }

    func setReservesSectionIndexSpace(_ reserves: Bool) {
        trailingConstraint?.constant = -(reserves ? Self.trailingInsetWithIndex : Self.trailingInsetWithoutIndex)
    }

    required init?(coder: NSCoder) { nil }

    /// Filled stars use the theme accent so they stay consistent even when a parent
    /// screen rebinds the navigation tint to artwork colors.
    private func ratingStars(_ rating: Int, accent: UIColor) -> NSAttributedString {
        let filled = max(0, min(5, rating))
        let font = trailingLabel.font ?? .preferredFont(forTextStyle: .subheadline)
        let stars = NSMutableAttributedString(
            string: String(repeating: "★", count: filled),
            attributes: [.font: font, .foregroundColor: accent]
        )
        stars.append(NSAttributedString(
            string: String(repeating: "☆", count: 5 - filled),
            attributes: [.font: font, .foregroundColor: UIColor.tertiaryLabel]
        ))
        return stars
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelArtworkLoad()
        artworkToken = nil
        artworkView.image = nil
        setPlaying(false, accent: playingView.tintColor ?? .label)
        setDownloadStatus(.none, accent: .clear)
        explicitBadge.isHidden = true
        favoriteView.isHidden = true
        smartView.isHidden = true
        trailingLabel.attributedText = nil
        trailingLabel.isHidden = false
    }

    func configure(
        title: String,
        subtitle: String,
        trailingText: String?,
        trailingRating: Int?,
        artworkToken: String?,
        symbol: String,
        isPlaying: Bool,
        downloadStatus: DownloadStatus = .none,
        isExplicit: Bool = false,
        isFavorite: Bool = false,
        isSmartPlaylist: Bool = false,
        accent: UIColor
    ) {
        titleLabel.text = title
        subtitleLabel.text = subtitle
        explicitBadge.isHidden = !isExplicit
        explicitBadge.applyBorderColor()
        favoriteView.isHidden = !isFavorite
        favoriteView.tintColor = accent
        smartView.isHidden = !isSmartPlaylist
        if let trailingRating {
            trailingLabel.attributedText = ratingStars(trailingRating, accent: accent)
            trailingLabel.isHidden = false
        } else {
            // Assigning `text` after `attributedText` leaves the old attributes behind on
            // a reused cell, so the attributed value has to be cleared first.
            trailingLabel.attributedText = nil
            trailingLabel.text = trailingText
            trailingLabel.isHidden = trailingText == nil
        }
        setPlaying(isPlaying, accent: accent)
        setDownloadStatus(downloadStatus, accent: accent)
        let tokenChanged = self.artworkToken != artworkToken
        if tokenChanged {
            cancelArtworkLoad()
        }
        self.artworkToken = artworkToken
        // Any cached size beats a grey box: coming back from a detail screen or the player,
        // the only render in memory is a larger one. `beginArtworkLoadIfNeeded` still
        // fetches the thumbnail, since it only skips on an exact-size hit.
        if let token = artworkToken,
           let cached = ArtworkImageCache.shared.bestAvailableImage(for: token, size: ArtworkPixelSize.thumbnail) {
            artworkView.contentMode = .scaleAspectFill
            artworkView.tintColor = nil
            artworkView.image = cached.image
        } else if artworkToken == nil || artworkToken?.isEmpty == true {
            artworkView.image = UIImage(systemName: symbol)
            artworkView.tintColor = .secondaryLabel
            artworkView.contentMode = .center
        } else if tokenChanged {
            artworkView.image = nil
            artworkView.backgroundColor = .secondarySystemFill
        }
    }

    func setDownloadStatus(_ status: DownloadStatus, accent: UIColor) {
        // Hide the whole accessory when idle so UIStackView collapses it — matching
        // EntityRow / the player, where the subtitle sits flush under the title.
        if status == .none {
            downloadSpinner.stopAnimating()
            downloadView.isHidden = true
            downloadView.image = nil
            downloadContainer.isHidden = true
            return
        }
        downloadContainer.isHidden = false
        downloadWidthConstraint?.constant = 14
        switch status {
        case .none:
            return
        case .pending, .downloading:
            downloadView.isHidden = true
            downloadView.image = nil
            downloadSpinner.color = accent
            downloadSpinner.startAnimating()
        case .waiting:
            downloadSpinner.stopAnimating()
            downloadView.isHidden = false
            downloadView.tintColor = .secondaryLabel
            downloadView.image = UIImage(systemName: "arrow.down.circle.fill")
            downloadView.accessibilityLabel = "Waiting for Wi-Fi"
        case .partial:
            downloadSpinner.stopAnimating()
            downloadView.isHidden = false
            downloadView.tintColor = accent
            downloadView.image = UIImage(systemName: "arrow.down.circle")
            downloadView.accessibilityLabel = "Partially downloaded"
        case .cached:
            downloadSpinner.stopAnimating()
            downloadView.isHidden = false
            // Same accent hue as downloaded, dialed back so prefetch reads softer.
            downloadView.tintColor = accent.withAlphaComponent(0.6)
            downloadView.image = UIImage(systemName: "music.note.square.stack")
            downloadView.accessibilityLabel = "Cached"
        case .downloaded:
            downloadSpinner.stopAnimating()
            downloadView.isHidden = false
            downloadView.tintColor = accent
            downloadView.image = UIImage(systemName: "arrow.down.circle.fill")
            downloadView.accessibilityLabel = "Downloaded"
        case .failed:
            downloadSpinner.stopAnimating()
            downloadView.isHidden = false
            downloadView.tintColor = .systemOrange
            downloadView.image = UIImage(systemName: "exclamationmark.circle")
            downloadView.accessibilityLabel = "Download failed"
        }
    }

    func setPlaying(_ isPlaying: Bool, accent: UIColor) {
        playingView.tintColor = accent
        // Re-adding the effect on every reconfigure restarts the animation, so
        // only touch it when the state actually flips.
        guard playingView.isHidden == isPlaying else { return }
        playingView.isHidden = !isPlaying
        if isPlaying {
            playingView.addSymbolEffect(.variableColor.iterative, options: .repeating, animated: false)
        } else {
            playingView.removeAllSymbolEffects()
        }
    }

    func beginArtworkLoadIfNeeded(token: String?, symbol: String, priority: TaskPriority) {
        guard let token, !token.isEmpty else { return }
        // Keep an in-flight load (including one waiting on cold-launch auth).
        if artworkTask != nil, artworkToken == token { return }
        if artworkView.image != nil,
           ArtworkImageCache.shared.image(for: token, size: ArtworkPixelSize.thumbnail) != nil {
            return
        }
        cancelArtworkLoad()
        artworkToken = token
        artworkTask = Task(priority: priority) { [weak self] in
            guard let self else { return }
            let image = await VisibleArtworkLoader.load(
                token: token,
                size: ArtworkPixelSize.thumbnail,
                priority: priority
            )
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.artworkToken == token else { return }
                self.artworkTask = nil
                if let image {
                    self.artworkView.contentMode = .scaleAspectFill
                    self.artworkView.tintColor = nil
                    self.artworkView.image = image
                }
            }
        }
    }

    func cancelArtworkLoad() {
        artworkTask?.cancel()
        artworkTask = nil
    }
}
