import SwiftUI
import SwiftData
import VerodromeKit

struct PlaylistEditView: View {
    let playlistID: String?
    @Environment(\.dismiss) private var dismiss
    @Query private var playlists: [Playlist]
    @State private var name = ""
    @State private var isSaving = false
    @State private var errorMessage: String?
    /// Whose server a new playlist goes on, while several accounts are on screen.
    @State private var accountKey = LibraryScope.shared.accountKeys.first

    init(playlistID: String?) {
        self.playlistID = playlistID
        if let playlistID {
            _playlists = Query(filter: #Predicate<Playlist> { $0.compoundRemoteId == playlistID })
        } else {
            _playlists = Query(filter: #Predicate<Playlist> { $0.remoteId == "" })
        }
    }

    var body: some View {
        Form {
            Section("Details") {
                TextField("Playlist Name", text: $name)
                if playlistID == nil, LibraryScope.shared.isMerged {
                    Picker("Account", selection: $accountKey) {
                        let labels = AccountLabels.current
                        ForEach(LibraryScope.shared.accountKeys, id: \.self) { key in
                            Text(labels.name(ofAccount: key) ?? key).tag(Optional(key))
                        }
                    }
                }
            }
            if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle(playlistID == nil ? "New Playlist" : "Edit Playlist")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    Task { await save() }
                }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
            }
        }
        .onAppear { name = playlists.first?.name ?? "" }
    }

    @MainActor
    private func save() async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            if let existing = playlists.first {
                try await LibraryActions.shared.renamePlaylist(existing, name: trimmed)
            } else {
                _ = try await LibraryActions.shared.createPlaylist(name: trimmed, accountKey: accountKey)
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
