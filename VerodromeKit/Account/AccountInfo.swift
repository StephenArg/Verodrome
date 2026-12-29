import CryptoKit
import Foundation

public struct AccountInfo: Hashable, Codable, Sendable, Identifiable {
    public struct Key: Hashable, Codable, Sendable {
        public let serverHash: String
        public let userHash: String

        public init(serverHash: String, userHash: String) {
            self.serverHash = serverHash
            self.userHash = userHash
        }

        public var storageKey: String {
            "\(serverHash)_\(userHash)"
        }
    }

    public let key: Key
    public let serverURL: String
    public let username: String
    public let displayName: String

    public var id: String { key.storageKey }

    public init(serverURL: String, username: String, displayName: String? = nil) {
        let address = AccountInfo.cleanServerURL(serverURL)
        let normalizedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // The key ignores case altogether, so an address typed another way next time still
        // finds this account's library.
        self.key = Key(
            serverHash: AccountInfo.sha256(address.lowercased()),
            userHash: AccountInfo.sha256(normalizedUsername)
        )
        self.serverURL = address
        self.username = normalizedUsername
        self.displayName = displayName ?? normalizedUsername
    }

    public init(key: Key, serverURL: String, username: String, displayName: String) {
        self.key = key
        self.serverURL = serverURL
        self.username = username
        self.displayName = displayName
    }

    /// The address as it is stored and signed in to. Scheme and host are the same in any
    /// case; a path is not: a server under `/Music` doesn't answer at `/music`.
    public static func cleanServerURL(_ urlString: String) -> String {
        var trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if !trimmed.lowercased().hasPrefix("http") {
            trimmed = "https://" + trimmed
        }
        guard let scheme = trimmed.range(of: "://") else { return trimmed }
        let address = trimmed[scheme.upperBound...]
        let hostEnd = address.firstIndex { "/?#".contains($0) } ?? address.endIndex
        let hostStart = address[..<hostEnd].lastIndex(of: "@").map { address.index(after: $0) } ?? address.startIndex
        return trimmed[..<scheme.upperBound].lowercased() + address[..<hostStart]
            + address[hostStart..<hostEnd].lowercased() + address[hostEnd...]
    }

    public static func sha256(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
