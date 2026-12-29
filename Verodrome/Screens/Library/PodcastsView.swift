import SwiftUI
import SwiftData
import VerodromeKit

struct PodcastsView: View {
    @Query(sort: \Podcast.title) private var stored: [Podcast]
    @ObservedObject private var scope = LibraryScope.shared

    private var podcasts: [Podcast] { stored.filter(scope.filter.includes) }

    var body: some View {
        List(podcasts, id: \.compoundRemoteId) { podcast in
            NavigationLink {
                PodcastDetailView(podcastID: podcast.compoundRemoteId)
            } label: {
                EntityRow(
                    title: podcast.title,
                    subtitle: podcast.rowSubtitle(episodeCount: podcast.episodeCount),
                    artworkURL: podcast.coverID,
                    symbol: "mic.fill"
                )
            }
            .verodromePlainRow()
        }
        .verodromePlainList()
        .navigationTitle("Podcasts")
    }
}
