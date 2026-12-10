import SwiftUI

/// One of the phone's lists. Tapping a row plays it on the phone and opens Now Playing.
struct BrowseListView: View {
    let list: WatchBrowseList
    let onStarted: () -> Void

    @EnvironmentObject private var connection: WatchConnection
    @State private var phase: Phase = .loading
    @State private var startingItemId: String?
    @State private var playErrorMessage: String?

    private enum Phase {
        case loading
        case loaded([WatchItem])
        case failed(String)
    }

    var body: some View {
        content
            .navigationTitle(list.title)
            .task { await load() }
            .alert(
                "Couldn't Play",
                isPresented: Binding(get: { playErrorMessage != nil }, set: { if !$0 { playErrorMessage = nil } }),
                presenting: playErrorMessage
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .loading:
            ProgressView()
        case .failed(let message):
            ScrollView {
                VStack(spacing: 10) {
                    Text(message)
                        .multilineTextAlignment(.center)
                    Button("Try Again") {
                        Task { await load() }
                    }
                }
            }
        case .loaded(let items) where items.isEmpty:
            Text(list.emptyMessage)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        case .loaded(let items):
            List(items) { item in
                Button {
                    Task { await play(item) }
                } label: {
                    ItemRow(item: item, isStarting: startingItemId == item.id)
                }
                .disabled(startingItemId != nil)
            }
        }
    }

    private func load() async {
        if case .failed = phase { phase = .loading }
        do {
            phase = .loaded(try await connection.items(for: list))
        } catch {
            phase = .failed(watchErrorMessage(error))
        }
    }

    private func play(_ item: WatchItem) async {
        startingItemId = item.id
        defer { startingItemId = nil }
        do {
            try await connection.play(item, from: list)
            onStarted()
        } catch {
            playErrorMessage = watchErrorMessage(error)
        }
    }
}

private struct ItemRow: View {
    let item: WatchItem
    let isStarting: Bool

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .lineLimit(2)
                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if isStarting {
                ProgressView()
                    .frame(width: 20, height: 20)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Plays on your iPhone")
    }
}
