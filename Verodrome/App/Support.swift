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
