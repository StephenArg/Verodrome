import SwiftUI
import SwiftData
import VerodromeKit

struct PlaylistAddSongsView: View {
    let playlistID: String
    @Query private var playlists: [Playlist]
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var settings: SettingsStore

    @State private var songRows: [AddSongRow] = []
    @State private var selectedIDs: Set<String> = []
    @State private var isSaving = false
    @State private var searchText = ""
    @State private var debouncedSearch = ""

    init(playlistID: String) {
        self.playlistID = playlistID
        _playlists = Query(filter: #Predicate<Playlist> { $0.compoundRemoteId == playlistID })
    }

    var body: some View {
        List {
            ForEach(filteredRows) { row in
                Button {
                    toggle(row.id)
                } label: {
                    HStack {
                        EntityRow(
                            title: row.title,
                            subtitle: row.subtitle,
                            artworkURL: row.artworkToken,
                            isExplicit: row.isExplicit
                        )
                        Spacer()
                        if selectedIDs.contains(row.id) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .navigationTitle("Add Songs")
        .searchable(text: $searchText, prompt: "Filter songs")
        .debouncedSearch(text: $searchText) { newValue in
            debouncedSearch = newValue
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Add (\(selectedIDs.count))") {
                    Task { await addSelected() }
                }
                .disabled(selectedIDs.isEmpty || isSaving)
            }
        }
        .task(id: settings.hideExplicitSongs) {
            await reload()
        }
        .task(id: debouncedSearch) {
            await reload()
        }
    }

    private var filteredRows: [AddSongRow] {
        let search = debouncedSearch
        guard !search.isEmpty else { return songRows }
        return songRows.filter {
            $0.title.localizedStandardContains(search)
                || $0.subtitle.localizedStandardContains(search)
        }
    }

    private func toggle(_ id: String) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func reload() async {
        let hideExplicit = settings.hideExplicitSongs
        let rows = await Self.fetchSongs(hideExplicit: hideExplicit)
        songRows = rows
    }

    private static func fetchSongs(hideExplicit: Bool) async -> [AddSongRow] {
        do {
            let filter = LibraryScope.current
            return try await PersistentStorage.shared.backgroundActor.perform { context in
                try filter.fetch(FetchDescriptor<Song>(sortBy: [SortDescriptor(\Song.sortTitle)]), in: context)
                    .filter { !hideExplicit || !$0.isLyricsExplicit }
                    .map(AddSongRow.init)
            }
        } catch {
            return []
        }
    }

    @MainActor
    private func addSelected() async {
        guard let playlist = playlists.first else { return }
        let selectedCompoundIds = selectedIDs
        var descriptor = FetchDescriptor<Song>(
            predicate: #Predicate<Song> { selectedCompoundIds.contains($0.compoundRemoteId) }
        )
        descriptor.fetchLimit = selectedCompoundIds.count
        let selected = (try? modelContext.fetch(descriptor)) ?? []
        isSaving = true
        defer { isSaving = false }
        try? await LibraryActions.shared.addSongs(selected, to: playlist)
        dismiss()
    }
}

struct AddSongRow: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let subtitle: String
    let artworkToken: String?
    let isExplicit: Bool

    init(song: Song) {
        id = song.compoundRemoteId
        title = song.title
        subtitle = song.artistName ?? "Unknown"
        artworkToken = song.displayCoverID
        isExplicit = song.isLyricsExplicit
    }
}
