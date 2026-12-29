import Foundation

/// The sign-in of one account and everything that talks to its server.
///
/// Each signed-in account has its own, so that a sync, a download or an edit belongs to the
/// same server from start to end, whichever account is shown meanwhile.
@MainActor
public final class AccountSession {
    public let info: AccountInfo
    public var key: AccountInfo.Key { info.key }
    /// `AccountInfo.Key.storageKey`, which is what library objects are filed under.
    public var accountKey: String { info.key.storageKey }

    let proxy: BackendProxy
    public let mutationOutbox: LibraryMutationOutbox
    public internal(set) var mutationSyncer: LibraryMutationSyncer?
    /// Set once the server has accepted the sign-in.
    public internal(set) var librarySyncer: (any LibrarySyncer)?
    /// The ingester behind `librarySyncer`, so on-demand fetches outside a sync can still
    /// persist what they pulled.
    public internal(set) var libraryIngester: (any LibraryIngesting)?
    /// Coalesces overlapping sign-ins (launch, Home, background sync), so the id check can't
    /// present and dismiss its overlay three times on one launch.
    var signIn: Task<(any LibrarySyncer)?, Error>?
    /// When the server was last asked to sign in.
    var lastSignIn: ContinuousClock.Instant?
    /// The server has refused the stored password twice. Not asked again until the user
    /// switches to this account.
    var isRejected = false
    let credentialRecheck = CredentialRecheck()

    public var isAuthenticated: Bool { proxy.isAuthenticated }
    var sharing: ShareManaging? { proxy.sharing }

    init(info: AccountInfo, proxy: BackendProxy = BackendProxy(), outboxDirectory: URL? = nil) {
        self.info = info
        self.proxy = proxy
        mutationOutbox = LibraryMutationOutbox(directory: outboxDirectory, accountKey: info.key.storageKey)
    }

    /// The account was signed out or signed in anew.
    func close() {
        credentialRecheck.cancel()
        signIn?.cancel()
        signIn = nil
        librarySyncer = nil
        libraryIngester = nil
        proxy.logout()
    }
}
