import Foundation
import WatchConnectivity

/// The watch end of the remote: asks the iPhone app for lists and playback, and keeps
/// the latest Now Playing it was sent.
///
/// Requests go through `sendMessageData`, which wakes the iPhone app in the background
/// if it isn't running, so the phone can stay in a pocket.
@MainActor
final class WatchConnection: NSObject, ObservableObject {
    @Published private(set) var nowPlaying: WatchNowPlaying?
    @Published private(set) var isPhoneReachable = false

    private let session: WCSession? = WCSession.isSupported() ? .default : nil
    private static let replyTimeout: Duration = .seconds(25)

    override init() {
        super.init()
        session?.delegate = self
        session?.activate()
    }

    func items(for list: WatchBrowseList) async throws -> [WatchItem] {
        guard case .items(let items) = try await send(.list(list)) else { throw WatchFailure.unavailable }
        return items
    }

    func play(_ item: WatchItem, from list: WatchBrowseList) async throws {
        _ = try await send(.play(item, list: list))
    }

    func shuffleAll() async throws {
        _ = try await send(.shuffleAll)
    }

    /// Flips the heart straight away; the phone's answer then confirms or undoes it.
    func toggleFavorite() async throws {
        let before = nowPlaying
        if var state = nowPlaying, state.canFavorite {
            state.isFavorite.toggle()
            nowPlaying = state
        }
        do {
            _ = try await send(.toggleFavorite)
        } catch {
            nowPlaying = before
            throw error
        }
    }

    /// Asks for the current state instead of waiting for the next change, for when
    /// the app comes to the front.
    func refreshNowPlaying() async {
        _ = try? await send(.nowPlaying)
    }

    private func send(_ request: WatchRequest) async throws -> WatchResponse {
        guard let session else { throw WatchFailure.unavailable }
        // Activation finishes shortly after launch; a list opened straight away waits
        // for it rather than failing.
        let deadline = Date.now.addingTimeInterval(3)
        while session.activationState != .activated || !session.isReachable, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard session.activationState == .activated else { throw WatchFailure.unavailable }
        guard session.isReachable else { throw WatchFailure.phoneUnreachable }
        let payload = try WatchRemote.encode(WatchRequestEnvelope(request))
        let reply: Data = try await withCheckedThrowingContinuation { continuation in
            let pending = PendingReply(continuation)
            session.sendMessageData(
                payload,
                replyHandler: { pending.resume(with: .success($0)) },
                errorHandler: { pending.resume(with: .failure($0)) }
            )
            // A phone that drops away mid-request may never answer, and the system's own
            // timeout is long enough to leave a list spinning. Give up first. The bound
            // sits above the phone's cold start, which waits up to 20s for the library.
            Task {
                try? await Task.sleep(for: Self.replyTimeout)
                let failure: WatchFailure = session.isReachable ? .unavailable : .phoneUnreachable
                pending.resume(with: .failure(failure))
            }
        }
        let response: WatchResponse
        do {
            response = try WatchRemote.decode(WatchResponse.self, from: reply)
        } catch {
            throw WatchFailure.unsupportedVersion
        }
        switch response {
        case .failed(let failure):
            throw failure
        case .nowPlaying(let state):
            nowPlaying = state
        case .items, .started:
            break
        }
        return response
    }

    fileprivate func apply(context: [String: Any]) {
        guard (context[WatchRemote.versionKey] as? Int) == WatchRemote.protocolVersion else { return }
        nowPlaying = (context[WatchRemote.nowPlayingKey] as? Data)
            .flatMap { try? WatchRemote.decode(WatchNowPlaying.self, from: $0) }
    }

    fileprivate func updateReachability(_ reachable: Bool) {
        isPhoneReachable = reachable
    }
}

/// Resumes a reply continuation once: the phone's answer, its error and the timeout can
/// each arrive, on different queues, and only the first may count.
private final class PendingReply: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, any Error>?

    init(_ continuation: CheckedContinuation<Data, any Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<Data, any Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

/// A user-facing line for anything `WatchConnection` throws.
func watchErrorMessage(_ error: any Error) -> String {
    if let failure = error as? WatchFailure {
        return failure.message
    }
    if let wcError = error as? WCError, wcError.code == .notReachable {
        return WatchFailure.phoneUnreachable.message
    }
    return WatchFailure.unavailable.message
}

extension WatchConnection: WCSessionDelegate {
    nonisolated func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: (any Error)?
    ) {
        let context = session.receivedApplicationContext
        let reachable = session.isReachable
        Task { @MainActor in
            self.apply(context: context)
            self.updateReachability(reachable)
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in self.apply(context: applicationContext) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        let reachable = session.isReachable
        Task { @MainActor in self.updateReachability(reachable) }
    }
}
