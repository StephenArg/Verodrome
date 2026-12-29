import Foundation

/// The stored username/password is no longer accepted.
///
/// Subsonic and Navidrome send the password (or a hash of it) on every REST call, so
/// code `40` / HTTP `401` means the account itself is wrong — not a missing permission.
/// `44` is the same answer for an API key that was revoked or never existed.
/// Ampache's equivalent is a refused handshake, which its client turns into an HTTP 401.
/// Codes that look similar but are not this, and must not sign the user out:
///
/// - Subsonic `41` / `42`: this client or server does not speak that auth scheme.
///   `BackendProxy` tries token, then Ampache, then legacy; `41` is the expected
///   miss while probing.
/// - Subsonic `50` / Ampache XML `401`: the user is signed in but cannot do *this*
///   operation (sharing off, admin-only method, someone else's playlist).
/// - Ampache `4701` on any other call: the *session* expired. The password may still be fine.
/// - Ampache `4703`: a feature the server has switched off, such as podcasts.
enum CredentialFailure {
    static let invalidApiKeyCode = 44

    /// Set for one sign-in, and the requests made for it, at a time.
    @TaskLocal private static var isIgnoring = false

    /// Subsonic `40` / `44`, or HTTP 401 on a call that
    /// authenticates with the password itself (Subsonic REST, Navidrome `/auth/login`).
    static func matches(_ error: Error) -> Bool {
        if let xml = error as? XmlParseError, case .serverError(let code, _) = xml {
            return code == 40 || code == invalidApiKeyCode
        }
        if let api = error as? BackendApiError, case .http(let status, _) = api {
            return status == 401
        }
        return false
    }

    /// Login detection walks several API dialects with the same password. A `40` from
    /// the first candidate is "not this dialect", not "wipe the current session" —
    /// especially while adding a second account, when the active session is still valid.
    static func ignoring<T>(_ body: () async throws -> T) async throws -> T {
        try await $isIgnoring.withValue(true) { try await body() }
    }

    /// Posts `.credentialsRejected` unless a login probe is in flight. The session flag
    /// on the transport should already have been cleared by the caller.
    ///
    /// - Parameter owner: the `BackendProxy.id` whose sign-in it was.
    static func reportIfNeeded(_ error: Error, owner: UUID? = nil) {
        guard matches(error), !isIgnoring else { return }
        NotificationCenter.default.post(name: .credentialsRejected, object: owner)
    }
}
