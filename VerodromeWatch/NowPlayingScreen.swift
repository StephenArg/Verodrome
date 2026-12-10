import SwiftUI
import WatchKit

/// The system Now Playing controls (play/pause, skip, volume on the Digital Crown),
/// which drive the iPhone's player directly, plus the favorite heart.
struct NowPlayingScreen: View {
    @EnvironmentObject private var connection: WatchConnection
    @State private var errorMessage: String?

    var body: some View {
        NowPlayingView()
            .toolbar {
                if let state = connection.nowPlaying, state.canFavorite {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await toggleFavorite() }
                        } label: {
                            Image(systemName: state.isFavorite ? "heart.fill" : "heart")
                        }
                        .accessibilityLabel(state.isFavorite ? "Remove from Favorites" : "Add to Favorites")
                    }
                }
            }
            .alert(
                "Couldn't Update Favorite",
                isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
                presenting: errorMessage
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
    }

    private func toggleFavorite() async {
        do {
            try await connection.toggleFavorite()
            WKInterfaceDevice.current().play(.click)
        } catch {
            errorMessage = watchErrorMessage(error)
        }
    }
}
