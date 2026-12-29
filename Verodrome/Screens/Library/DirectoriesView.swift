import SwiftUI
import VerodromeKit

struct DirectoriesView: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var scope = LibraryScope.shared

    var body: some View {
        // Folders are a server's own, so with the libraries mixed each keeps its own list.
        if scope.isMerged {
            let labels = AccountLabels.current
            List(scope.accountKeys, id: \.self) { key in
                NavigationLink {
                    root(ofAccount: key, title: labels.name(ofAccount: key) ?? "Directories")
                } label: {
                    Label(labels.name(ofAccount: key) ?? "Server", systemImage: "folder.fill")
                }
            }
            .verodromeScreenBackground()
            .navigationTitle("Directories")
        } else {
            root(ofAccount: account.activeAccountKey()?.storageKey, title: "Directories")
        }
    }

    @ViewBuilder
    private func root(ofAccount key: String?, title: String) -> some View {
        if VerodromeKit.shared.apiType(ofAccount: key) == .ampache {
            ContentUnavailableView(
                "Not Supported",
                systemImage: "folder.badge.questionmark",
                description: Text("Directory browsing is available on Subsonic servers only.")
            )
            .verodromeScreenBackground()
            .navigationTitle(title)
        } else {
            DirectoryBrowserView(accountKey: key, folderId: nil, title: title)
        }
    }
}

struct DirectoryBrowserView: View {
    let accountKey: String?
    let folderId: String?
    let title: String

    @EnvironmentObject private var player: PlayerViewModel
    @State private var entries: [DirectoryEntry] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if isLoading {
                ProgressView("Loading…")
            } else if let errorMessage {
                ContentUnavailableView(
                    "Unable to Load",
                    systemImage: "exclamationmark.triangle",
                    description: Text(errorMessage)
                )
            } else if entries.isEmpty {
                ContentUnavailableView(
                    "Empty Folder",
                    systemImage: "folder",
                    description: Text("No items in this directory.")
                )
            } else {
                List {
                    ForEach(entries) { entry in
                        switch entry.kind {
                        case .folder, .artist, .album:
                            NavigationLink {
                                DirectoryBrowserView(accountKey: accountKey, folderId: entry.id, title: entry.name)
                            } label: {
                                EntityRow(
                                    title: entry.name,
                                    subtitle: entry.kind.rawValue.capitalized,
                                    artworkURL: entry.coverID(accountKey: accountKey),
                                    symbol: entry.kind == .folder ? "folder.fill" : "square.stack.fill"
                                )
                            }
                        case .song:
                            Button {
                                play(from: entry)
                            } label: {
                                EntityRow(
                                    title: entry.name,
                                    subtitle: entry.artistName ?? entry.albumName ?? "Song",
                                    artworkURL: entry.coverID(accountKey: accountKey),
                                    isPlaying: player.currentItem?.playableId == ScopedID.make(entry.id, account: accountKey),
                                    trailing: entry.duration.map(formatDuration)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .verodromeScreenBackground()
        .navigationTitle(title)
        .task(id: folderId) { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            guard let syncer = try await VerodromeKit.shared.ensureLibrarySyncer(forAccount: accountKey) else {
                errorMessage = "Not connected to a server."
                return
            }
            entries = try await syncer.listMusicDirectory(folderId: folderId)
        } catch let error as BackendApiError {
            if case .unsupportedOperation(let detail) = error {
                errorMessage = detail
            } else {
                errorMessage = error.localizedDescription
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func play(from entry: DirectoryEntry) {
        let songs = entries.compactMap { $0.asQueueItem(accountKey: accountKey) }
        guard let item = entry.asQueueItem(accountKey: accountKey),
              let index = songs.firstIndex(where: { $0.playableId == item.playableId }) else { return }
        player.play(items: songs, startAt: index, origin: .song(item.title))
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        String(format: "%d:%02d", Int(duration) / 60, Int(duration) % 60)
    }
}
