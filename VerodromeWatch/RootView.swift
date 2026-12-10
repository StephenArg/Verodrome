import SwiftUI

/// Now Playing on top when the phone has something loaded, then the lists and
/// Shuffle All.
struct RootView: View {
    @EnvironmentObject private var connection: WatchConnection
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [WatchRoute] = []
    @State private var isShuffling = false
    @State private var errorMessage: String?

    private static let lists: [WatchBrowseList] = [.recentlyPlayed, .playlists, .favorites, .recentlyAdded]

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let nowPlaying = connection.nowPlaying {
                    Section {
                        NavigationLink(value: WatchRoute.nowPlaying) {
                            NowPlayingRow(state: nowPlaying)
                        }
                    }
                }

                Section {
                    ForEach(Self.lists, id: \.self) { list in
                        NavigationLink(value: WatchRoute.list(list)) {
                            Label(list.title, systemImage: list.systemImage)
                        }
                    }
                    Button {
                        Task { await shuffleAll() }
                    } label: {
                        HStack {
                            Label("Shuffle All", systemImage: "shuffle")
                            if isShuffling {
                                Spacer()
                                ProgressView()
                                    .frame(width: 20, height: 20)
                            }
                        }
                    }
                    .disabled(isShuffling)
                }

                if !connection.isPhoneReachable {
                    Section {
                        Text(WatchFailure.phoneUnreachable.message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Verodrome")
            .navigationDestination(for: WatchRoute.self) { route in
                switch route {
                case .nowPlaying:
                    NowPlayingScreen()
                case .list(let list):
                    BrowseListView(list: list, onStarted: showNowPlaying)
                }
            }
        }
        .alert(
            "Couldn't Shuffle",
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
            presenting: errorMessage
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await connection.refreshNowPlaying()
        }
    }

    /// Back from Now Playing goes to this list, not to the list the music came from.
    private func showNowPlaying() {
        path = [.nowPlaying]
    }

    private func shuffleAll() async {
        isShuffling = true
        defer { isShuffling = false }
        do {
            try await connection.shuffleAll()
            showNowPlaying()
        } catch {
            errorMessage = watchErrorMessage(error)
        }
    }
}

private struct NowPlayingRow: View {
    let state: WatchNowPlaying

    var body: some View {
        HStack(spacing: 10) {
            CoverThumbnail(data: state.artwork)
            VStack(alignment: .leading, spacing: 1) {
                Text(state.title)
                    .font(.headline)
                    .lineLimit(1)
                if let artist = state.artist {
                    Text(artist)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if state.isPlaying {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.footnote)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Shows Now Playing")
    }

    private var accessibilityLabel: String {
        let playing = state.isPlaying ? "Playing" : "Paused"
        return [playing, state.title, state.artist].compactMap { $0 }.joined(separator: ", ")
    }
}

private struct CoverThumbnail: View {
    let data: Data?

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "music.note")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .frame(width: 36, height: 36)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }
}
