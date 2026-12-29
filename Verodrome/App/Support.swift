import Foundation
import VerodromeKit

/// Where people reach the maintainer.
enum Support {
    /// The Maintainer Chat server. The app only asks it for anything when somebody opens the chat.
    static let chatServer = URL(string: "https://feedback.vero-fide.com")

    static let gitHub = URL(string: "https://github.com/StephenArg/Verodrome")!
    static let discord = URL(string: "https://discord.com/invite/ghjJG56EUS")!
    static let issues = URL(string: "https://github.com/StephenArg/Verodrome/issues")!
    static let buyMeACoffee = URL(string: "https://buymeacoffee.com/vero.fide")!

    static let chat = MaintainerChat(server: chatServer)
}

/// Starts the library for something other than the app's own window: Siri, a shortcut or the
/// Watch, any of which can launch the app in the background.
@MainActor
enum LibraryStartup {
    /// Waits until the library and player exist. The rest of start-up, which includes a round
    /// trip to the server, carries on without holding up the caller.
    static func ensureStarted() async {
        let kit = VerodromeKit.shared
        guard !kit.isInitialized else { return }
        // The app's own launch task does this before `initialize()`. When this request is
        // what launched the app there is no launch task, so do it here. If the launch task
        // is already running, `initialize()` joins it.
        PersistentStorage.shared.configureMainContext()
        Task { await kit.initialize() }
        // `initialize()` sets `isInitialized` before its server round trip.
        let deadline = Date.now.addingTimeInterval(20)
        while !kit.isInitialized, Date.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }
}

/// Products and their versions. Never the server's address or a username.
enum AppVersions {
    static var app: String { info("CFBundleShortVersionString") }
    static var build: String { info("CFBundleVersion") }

    /// The server of the account in use, like "Navidrome" and "0.66.0 (aa84e645)".
    @MainActor
    static func server(accountStore: AccountStore, settings: SettingsStore) -> (name: String, version: String?)? {
        guard let key = accountStore.activeAccountKey(), let name = accountStore.serverTypeDisplayName else { return nil }
        return (name, settings.loadAccountSettings(for: key).serverVersion)
    }

    private static func info(_ key: String) -> String {
        Bundle.main.infoDictionary?[key] as? String ?? "?"
    }
}

extension MaintainerChat.Failure {
    var explanation: String {
        switch self {
        case .offline: "The chat can’t be reached right now. Try again later."
        case .unsupported: "The chat only works on an iPhone or iPad."
        case .notVerified: "This copy of Verodrome couldn’t be verified."
        case .appleUnavailable: "Apple’s check, which keeps the chat private, isn’t answering. Try again in a few minutes."
        case .tooMany: "That’s a lot of messages in a short time. Try again later."
        case .gone: "This chat has been deleted."
        case .server, .signedOut, .unknownKey: "Something went wrong on the server. Try again later."
        }
    }
}

extension Error {
    var chatFailure: MaintainerChat.Failure { self as? MaintainerChat.Failure ?? .server }
}

/// Names the account a playlist belongs to while several accounts' playlists are listed
/// together.
struct AccountLabels: Sendable {
    private let names: [String: String]

    @MainActor static var current: AccountLabels {
        guard LibraryScope.shared.isMerged else { return AccountLabels(names: [:]) }
        let accounts = AccountStore.shared.allAccounts().map(\.info)
        let names = accounts.map { info in
            let isShared = accounts.contains { $0.key != info.key && $0.username == info.username }
            let host = URL(string: info.serverURL)?.host ?? info.serverURL
            return (info.key.storageKey, isShared ? "\(info.username) on \(host)" : info.username)
        }
        return AccountLabels(names: Dictionary(names, uniquingKeysWith: { first, _ in first }))
    }

    func name(ofAccount account: String) -> String? { names[account] }

    func subtitle(_ text: String, account: String?) -> String {
        guard let account, let name = names[account] else { return text }
        return "\(text) · \(name)"
    }
}
