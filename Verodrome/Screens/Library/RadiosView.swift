import SwiftUI
import SwiftData
import VerodromeKit

struct RadiosView: View {
    @Query(sort: \Radio.title) private var stored: [Radio]
    @ObservedObject private var scope = LibraryScope.shared
    @EnvironmentObject private var player: PlayerViewModel

    private var radios: [Radio] { stored.filter(scope.filter.includes) }

    var body: some View {
        Group {
            if radios.isEmpty {
                ContentUnavailableView(
                    "No Radios",
                    systemImage: "dot.radiowaves.left.and.right",
                    description: Text("Internet radio stations from your server appear here.")
                )
            } else {
                List(radios, id: \.compoundRemoteId) { radio in
                    Button {
                        play(radio)
                    } label: {
                        EntityRow(
                            title: radio.title,
                            subtitle: radio.streamURL ?? "",
                            artworkURL: radio.coverID,
                            symbol: "dot.radiowaves.left.and.right",
                            isPlaying: player.currentItem?.playableId == radio.playableId
                        )
                    }
                    .buttonStyle(.plain)
                    .verodromePlainRow()
                    .disabled(radio.streamURL == nil)
                }
                .verodromePlainList()
            }
        }
        .verodromeScreenBackground()
        .navigationTitle("Radios")
    }

    private func play(_ radio: Radio) {
        guard let item = QueueItem.from(radio) else { return }
        player.play(items: [item], startAt: 0)
    }
}
