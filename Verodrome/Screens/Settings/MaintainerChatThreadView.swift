import SwiftUI
import VerodromeKit

/// One chat, with a field to add to it. Looks for replies while it is open.
struct MaintainerChatThreadView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.floatingPlayerHeight) private var floatingPlayerHeight

    @State var conversation: MaintainerChat.Conversation
    let onDelete: () -> Void

    @State private var text = ""
    /// The same for every try at sending `text`, so that it arrives once.
    @State private var messageId = UUID()
    @State private var isWorking = false
    @State private var isGone = false
    @State private var problem: String?
    @State private var isConfirmingDelete = false

    static let refreshInterval = Duration.seconds(10)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 4) {
                    ForEach(Array(conversation.messages.enumerated()), id: \.element.id) { index, message in
                        MessageBubble(message: message, showsDate: endsGroup(at: index))
                            .id(message.id)
                    }
                    if !conversation.allowsReplies {
                        Text("Replies are off. The maintainer can read this chat, but not answer.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.top, 12)
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 12)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: conversation.messages.last?.id) { _, last in
                withAnimation { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { composer }
        .verodromeScreenBackground()
        .navigationTitle(conversation.name ?? "Anonymous")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { menu }
        .confirmationDialog("Delete this chat?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
            Button("Delete Chat", role: .destructive) { Task { await delete() } }
        } message: {
            Text("It’s deleted for the maintainer too.")
        }
        .task(id: isWatching) { await watch() }
    }

    // MARK: - Writing

    private var composer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(.red)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message", text: $text, axis: .vertical)
                    .lineLimit(1...6)
                    .accessibilityLabel("Message")
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
                    // A changed text is another message, even if the last try did arrive.
                    .onChange(of: text) { messageId = UUID() }
                Button {
                    Task { await send() }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.system(size: 32))
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Send")
                .disabled(isWorking || player.isOfflineMode || !text.isChatMessage)
            }
            .disabled(isGone)
        }
        .padding(.leading)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .padding(.bottom, floatingPlayerHeight)
        .background(.bar)
    }

    private var notice: String? {
        if isGone { return MaintainerChat.Failure.gone.explanation }
        if player.isOfflineMode { return "Offline Mode is on." }
        return text.chatExcess ?? problem
    }

    private func send() async {
        await work {
            conversation = try await Support.chat.add(text, id: messageId, to: conversation.key)
            text = ""
        }
    }

    // MARK: - The chat itself

    private var menu: some View {
        Menu {
            Toggle("Allow Replies", systemImage: "arrowshape.turn.up.left", isOn: Binding(
                get: { conversation.allowsReplies },
                set: { allowed in
                    Task {
                        await work {
                            conversation = try await Support.chat.setAllowsReplies(allowed, in: conversation.key)
                        }
                    }
                }
            ))
            .disabled(isGone)
            Button("Delete Chat", systemImage: "trash", role: .destructive) { isConfirmingDelete = true }
        } label: {
            Label("Chat Options", systemImage: "ellipsis.circle")
        }
        .disabled(isWorking || player.isOfflineMode)
    }

    private func delete() async {
        await work {
            try await Support.chat.delete(conversation.key)
            onDelete()
        }
    }

    private func work(_ action: () async throws -> Void) async {
        isWorking = true
        problem = nil
        defer { isWorking = false }
        do {
            try await action()
        } catch {
            note(error)
        }
    }

    private func note(_ error: Error) {
        if error.chatFailure == .gone { isGone = true } else { problem = error.chatFailure.explanation }
    }

    // MARK: - Replies

    private var isWatching: Bool { scenePhase == .active && !player.isOfflineMode && !isGone }

    private func watch() async {
        while isWatching, !Task.isCancelled {
            // A failure here says nothing: the next look is seconds away.
            do {
                let latest = try await Support.chat.conversation(conversation.key)
                // An answer from before a message that has just been sent would hide it again.
                if !isWorking, latest.messages.count >= conversation.messages.count { conversation = latest }
                try await Support.chat.markSeen(latest)
            } catch {
                if error.chatFailure == .gone { isGone = true }
            }
            try? await Task.sleep(for: Self.refreshInterval)
        }
    }

    /// The date goes under the last of a few messages in a row.
    private func endsGroup(at index: Int) -> Bool {
        let messages = conversation.messages
        guard index + 1 < messages.count else { return true }
        let (this, next) = (messages[index], messages[index + 1])
        return this.isFromMaintainer != next.isFromMaintainer || next.date.timeIntervalSince(this.date) > 600
    }
}

private struct MessageBubble: View {
    @EnvironmentObject private var themeManager: ThemeManager
    @Environment(\.colorScheme) private var colorScheme
    let message: MaintainerChat.Message
    let showsDate: Bool

    var body: some View {
        VStack(alignment: message.isFromMaintainer ? .leading : .trailing, spacing: 4) {
            Text(message.isFromMaintainer ? Self.linked(message.text) : AttributedString(message.text))
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(fill, in: .rect(cornerRadius: 18))
                .accessibilityLabel("\(message.isFromMaintainer ? "Maintainer" : "You"): \(message.text)")
            if showsDate {
                Text(message.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: message.isFromMaintainer ? .leading : .trailing)
        .padding(message.isFromMaintainer ? .trailing : .leading, 48)
    }

    /// A wash of the accent color rather than the color itself: it can be any color, and the
    /// text has to stay readable on it.
    private var fill: Color {
        message.isFromMaintainer
            ? Color(uiColor: .secondarySystemGroupedBackground)
            : themeManager.accentColor.opacity(colorScheme == .dark ? 0.4 : 0.22)
    }

    /// The text with its web addresses as links.
    private static func linked(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        for match in detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
            guard let url = match.url, let range = Range(match.range, in: text),
                  let place = Range(range, in: result) else { continue }
            result[place].link = url
        }
        return result
    }
}
