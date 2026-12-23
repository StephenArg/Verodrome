import Foundation

/// Tries a rejected sign-in once more before the account is given up on.
///
/// Navidrome 0.64.1+ answers "wrong password" for a while after several failed logins for
/// the same username and address, even when the password is right. One stale device at home
/// is enough to trigger it, and signing out removes the account, so a rejection only counts
/// once it has outlived that block.
@MainActor
final class CredentialRecheck {
    enum Outcome: Equatable {
        /// The server took the credentials after all.
        case accepted
        /// It refused them again, so they really are wrong.
        case rejected
        /// The retry never got an answer about the credentials (offline, server error).
        case inconclusive
    }

    /// Navidrome's default `AuthWindowLength` is 20 seconds, counted from the first failure.
    nonisolated static let defaultDelay: Duration = .seconds(25)

    private let delay: Duration
    private var pending: (key: AccountInfo.Key, id: UUID, task: Task<Void, Never>)?

    init(delay: Duration = CredentialRecheck.defaultDelay) {
        self.delay = delay
    }

    /// Schedules one retry for `key`. Rejections tend to arrive in bursts, so further calls
    /// for the same account are ignored until this one has finished; a call for another
    /// account replaces it. `finish` is not called for a check that was cancelled.
    func start(
        for key: AccountInfo.Key,
        attempt: @escaping @MainActor () async throws -> Void,
        finish: @escaping @MainActor (Outcome) -> Void
    ) {
        if let pending {
            guard pending.key != key else { return }
            pending.task.cancel()
        }
        let id = UUID()
        let delay = delay
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let outcome = await Self.outcome(of: attempt)
            guard !Task.isCancelled, let self, self.pending?.id == id else { return }
            self.pending = nil
            finish(outcome)
        }
        pending = (key, id, task)
    }

    func cancel() {
        pending?.task.cancel()
        pending = nil
    }

    private static func outcome(of attempt: @MainActor () async throws -> Void) async -> Outcome {
        do {
            try await attempt()
            return .accepted
        } catch {
            return CredentialFailure.matches(error) ? .rejected : .inconclusive
        }
    }
}
