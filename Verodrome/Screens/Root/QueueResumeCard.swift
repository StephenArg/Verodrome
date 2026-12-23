import SwiftUI
import VerodromeKit

/// Offers the queue another device left on the server, just above the now-playing card.
/// Nothing changes on this device until Resume is tapped.
struct QueueResumeCard: View {
    let offer: RemoteQueueSync.Offer
    let onResume: () -> Void
    let onDismiss: () -> Void

    private static let cornerRadius: CGFloat = 10

    var body: some View {
        HStack(spacing: 10) {
            ArtworkView.thumbnail(offer.song.artId, symbol: "music.note")
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(heading)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(offer.song.title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            Button("Resume", action: onResume)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 8)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
    }

    private var heading: String {
        offer.otherAppName.map { "Continue from \($0)" } ?? "Continue from another device"
    }

    private var detail: String {
        let place = Duration.seconds(offer.position.rounded(.down)).formatted(.time(pattern: offer.position >= 3600 ? .hourMinuteSecond : .minuteSecond))
        guard let artist = offer.song.artistName, !artist.isEmpty else { return "At \(place)" }
        return "\(artist) · at \(place)"
    }
}

/// The card while there is an offer, and nothing otherwise. Its own view so that only this
/// part of the bottom bar follows the offer.
struct QueueResumeSlot: View {
    @EnvironmentObject private var remoteQueue: RemoteQueueSync

    var body: some View {
        VStack(spacing: 0) {
            if let offer = remoteQueue.offer {
                QueueResumeCard(
                    offer: offer,
                    onResume: { Task { await remoteQueue.acceptOffer() } },
                    onDismiss: { remoteQueue.dismissOffer() }
                )
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.84), value: remoteQueue.offer)
    }
}
