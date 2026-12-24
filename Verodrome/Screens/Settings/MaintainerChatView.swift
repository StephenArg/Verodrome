import SwiftUI
import VerodromeKit

/// The chats this device has with the maintainer, or the form to start the first one.
struct MaintainerChatView: View {
    @EnvironmentObject private var player: PlayerViewModel
    @Environment(\.scenePhase) private var scenePhase

    let title: String

    private enum Phase: Equatable {
        case checking, offlineMode, ready
        case unavailable(MaintainerChat.Failure)
    }

    @State private var phase = Phase.checking
    @State private var conversations: [MaintainerChat.Conversation] = []
    @State private var opened: MaintainerChat.Conversation?
    @State private var isStartingNew = false

    var body: some View {
        Group {
            switch phase {
            case .checking:
                ProgressView("Connecting…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .verodromeScreenBackground()
            case .offlineMode:
                unavailable(
                    "Offline Mode Is On", systemImage: "airplane",
                    text: "Turn it off in Settings to chat with the maintainer."
                )
            case .unavailable(let failure):
                unavailable(
                    failure == .offline ? "The Chat Is Offline" : "The Chat Isn’t Available",
                    systemImage: "bubble.left.and.exclamationmark.bubble.right",
                    text: failure.explanation, canRetry: failure != .unsupported
                )
            case .ready where conversations.isEmpty:
                NewChatForm(onStart: show)
            case .ready:
                list
            }
        }
        .navigationTitle(title)
        // Again on the way back from a chat, which may have changed or be gone.
        .task(id: [scenePhase == .active, player.isOfflineMode]) { await watch() }
        .navigationDestination(item: $opened) { conversation in
            MaintainerChatThreadView(conversation: conversation) {
                conversations.removeAll { $0.id == conversation.id }
                opened = nil
            }
        }
        .sheet(isPresented: $isStartingNew) {
            NavigationStack {
                NewChatForm(onStart: show)
                    .navigationTitle("New Chat")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel") { isStartingNew = false }
                        }
                    }
            }
        }
    }

    // MARK: - Chats

    private var list: some View {
        List {
            Section {
                Button { isStartingNew = true } label: {
                    Label("New Chat", systemImage: "square.and.pencil")
                }
                .listRowSeparator(.hidden, edges: .top)
            }
            .verodromePlainRow()

            Section("Your Chats") {
                ForEach(conversations) { conversation in
                    Button { opened = conversation } label: { ConversationRow(conversation: conversation) }
                        .buttonStyle(.plain)
                }
            }
            .verodromePlainRow()
        }
        .verodromePlainList()
        .refreshable { await load() }
    }

    private func show(_ conversation: MaintainerChat.Conversation) {
        isStartingNew = false
        conversations.removeAll { $0.id == conversation.id }
        conversations.insert(conversation, at: 0)
        opened = conversation
    }

    // MARK: - Loading

    private func watch() async {
        guard scenePhase == .active else { return }
        await load()
        while phase == .ready, !Task.isCancelled {
            try? await Task.sleep(for: MaintainerChatThreadView.refreshInterval)
            if !Task.isCancelled { await load() }
        }
    }

    private func load() async {
        guard !player.isOfflineMode else {
            phase = .offlineMode
            return
        }
        guard Support.chat.isSupported else {
            phase = .unavailable(.unsupported)
            return
        }
        // Once something is on screen it stays there while this looks for news, and also
        // when that fails: a half-written message mustn't disappear.
        if phase != .ready { phase = .checking }
        do {
            if phase != .ready, await !Support.chat.isOnline() { throw MaintainerChat.Failure.offline }
            let latest = try await Support.chat.conversations()
            guard !Task.isCancelled else { return }
            conversations = latest
            phase = .ready
        } catch {
            guard !Task.isCancelled, phase != .ready else { return }
            phase = .unavailable(error.chatFailure)
        }
    }

    private func unavailable(
        _ title: String, systemImage: String, text: String, canRetry: Bool = false
    ) -> some View {
        Form {
            Section {
                ContentUnavailableView {
                    Label(title, systemImage: systemImage)
                } description: {
                    Text(text)
                } actions: {
                    if canRetry {
                        Button("Try Again") { Task { await load() } }
                            .buttonStyle(.bordered)
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }
            SupportLinksSection()
        }
        .verodromePlainList()
    }
}

private struct ConversationRow: View {
    @EnvironmentObject private var themeManager: ThemeManager
    let conversation: MaintainerChat.Conversation

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(conversation.messages.first?.text ?? "")
                    .font(.body.weight(conversation.hasNewReply ? .semibold : .regular))
                    .lineLimit(1)
                Text(status)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if conversation.hasNewReply {
                Circle()
                    .fill(themeManager.accentColor)
                    .frame(width: 9, height: 9)
                    .accessibilityHidden(true)
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }

    private var status: String {
        let when = conversation.updated.formatted(.relative(presentation: .named))
        if conversation.hasNewReply { return "New reply, \(when)" }
        return conversation.messages.last?.isFromMaintainer == true ? "Reply \(when)" : "Sent \(when)"
    }
}

// MARK: - Starting a chat

private struct NewChatForm: View {
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var accountStore: AccountStore

    let onStart: (MaintainerChat.Conversation) -> Void

    private static let longestName = 60

    /// Kept through failed tries, so that sending again doesn't start a second chat.
    @State private var draft = MaintainerChat.Draft()
    @State private var name = ""
    @State private var includesVersions = true
    @State private var isSending = false
    @State private var problem: String?

    var body: some View {
        Form {
            Section {
                TextField("Anonymous", text: $name)
                    .textContentType(.nickname)
                    .autocorrectionDisabled()
                    .onChange(of: name) { _, new in
                        // Counted the way the server does.
                        var short = new
                        while short.utf16.count > Self.longestName { short.removeLast() }
                        if short != new { name = short }
                    }
            } header: {
                Text("Name")
            } footer: {
                Text("Leave it blank to stay anonymous.")
            }

            Section {
                TextField("What’s on your mind?", text: $draft.text, axis: .vertical)
                    .lineLimit(5...14)
                    .accessibilityLabel("Message")
            } header: {
                Text("Message")
            } footer: {
                if let excess = draft.text.chatExcess { Text(excess).foregroundStyle(.red) }
            }

            Section {
                Toggle("Allow Replies", isOn: $draft.allowsReplies)
                Toggle("Include Versions", isOn: $includesVersions)
            } footer: {
                Text("Replies show up here. Versions help with problems, and are only these:\n\(versions)")
            }
        }
        .verodromePlainList()
        .scrollDismissesKeyboard(.interactively)
        .interactiveDismissDisabled(isSending || !draft.text.isEmpty)
        .toolbar {
            // Up here, where the keyboard doesn't cover it.
            ToolbarItem(placement: .confirmationAction) {
                if isSending {
                    ProgressView()
                } else {
                    Button("Send") { Task { await send() } }
                        .disabled(!draft.text.isChatMessage)
                }
            }
        }
        .alert("Not Sent", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
    }

    private func send() async {
        isSending = true
        defer { isSending = false }
        draft.name = name.isEmpty ? nil : name
        draft.details = includesVersions ? versions : nil
        do {
            onStart(try await Support.chat.start(draft))
            draft = MaintainerChat.Draft()
            name = ""
        } catch {
            problem = error.chatFailure.explanation
        }
    }

    // MARK: - Versions

    /// Products and their versions. Never the server's address or the username.
    private var versions: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let system = "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
        return ["Verodrome \(version) (\(build))", system, Self.deviceModel, server]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private var server: String? {
        guard let key = accountStore.activeAccountKey() else { return nil }
        let account = settings.loadAccountSettings(for: key)
        guard let name = account.serverTypeName else { return nil }
        return [name, account.serverVersion].compactMap { $0 }.joined(separator: " ")
    }

    /// Like "iPhone18,1". `UIDevice.model` only says "iPhone".
    private static let deviceModel: String = {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }()
}

extension String {
    /// Whether the server takes it as a message.
    var isChatMessage: Bool { contains { !$0.isWhitespace } && chatExcess == nil }

    /// Says by how much the text is too long. Nil when it fits.
    var chatExcess: String? {
        let excess = utf16.count - Support.chat.longestText
        return excess > 0 ? "\(excess.formatted()) characters too long" : nil
    }
}
