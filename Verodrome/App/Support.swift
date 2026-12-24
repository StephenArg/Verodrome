import Foundation
import VerodromeKit

/// Where people reach the maintainer.
enum Support {
    /// The Maintainer Chat server. The app only asks it for anything when somebody opens the chat.
    static let chatServer = URL(string: "https://feedback.vero-fide.com")

    static let discord = URL(string: "https://discord.com/invite/ghjJG56EUS")!
    static let issues = URL(string: "https://github.com/StephenArg/Verodrome/issues")!

    static let chat = MaintainerChat(server: chatServer)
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
