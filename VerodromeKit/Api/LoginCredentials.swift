import Foundation

public struct LoginCredentials: Sendable, Equatable {
    public var serverURL: URL
    public var username: String
    public var password: String
    /// When set, login skips auto-detection and tries this dialect first.
    public var preferredApiType: BackendApiType?

    public init(
        serverURL: URL,
        username: String,
        password: String,
        preferredApiType: BackendApiType? = nil
    ) {
        self.serverURL = serverURL
        self.username = username
        self.password = password
        self.preferredApiType = preferredApiType
    }

    /// True when the secret is a Navidrome API key rather than a password.
    public var usesApiKey: Bool { Self.isApiKey(password) }

    /// Navidrome keys are always `nds_` and 22 letters or digits, specific enough to tell
    /// one from a password without asking the user which it is.
    public static func isApiKey(_ secret: String) -> Bool {
        secret.wholeMatch(of: /nds_[0-9A-Za-z]{22}/) != nil
    }

    /// Normalizes trailing slashes and ensures a usable base URL for REST endpoints.
    public var normalizedBaseURL: URL {
        var url = serverURL
        if url.path.hasSuffix("/") {
            url.deleteLastPathComponent()
        }
        return url
    }
}

extension LoginCredentials {
    public init?(serverURLString: String, username: String, password: String, preferredApiType: BackendApiType? = nil) {
        var trimmed = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.lowercased().hasPrefix("http://") && !trimmed.lowercased().hasPrefix("https://") {
            trimmed = "https://" + trimmed
        }
        // A key identifies its user, so it doesn't need a name next to it.
        guard let url = URL(string: trimmed), !username.isEmpty || Self.isApiKey(password) else { return nil }
        self.init(serverURL: url, username: username, password: password, preferredApiType: preferredApiType)
    }
}
