import Foundation

/// Downloads a single remote file while reporting byte progress via a continuation.
///
/// Used from three places at once: the caller, the session's own queue, and whoever cancels.
/// Everything that changes is behind `lock`, and `settle` hands the outcome over exactly once.
final class ProgressDownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var progressHandler: (@Sendable (Double) -> Void)?
    private var accepts: (@Sendable (URLResponse) -> Bool)?
    /// A session that has been torn down can't take new requests.
    private var isCancelled = false
    private var retries = 0
    /// The transfer whose callbacks count, when a refused one is followed by another.
    private var currentTask: URLSessionDownloadTask?
    /// Holds on to its delegate, this object, until it is invalidated in `cancel()`.
    private var session: URLSession!

    /// The response wasn't what `accepts` lets through.
    struct Refused: Error {}

    /// Overridden by tests to serve canned responses.
    nonisolated(unsafe) static var sessionConfiguration: URLSessionConfiguration = .default

    override init() {
        super.init()
        session = URLSession(configuration: Self.sessionConfiguration, delegate: self, delegateQueue: nil)
    }

    /// - Parameter accepts: looks at the response as soon as data arrives, so an unwanted
    ///   file isn't downloaded to the end. Throws `Refused` when it returns false.
    /// - Parameter patience: how long the server may stay silent.
    func download(
        from url: URL,
        accepts: (@Sendable (URLResponse) -> Bool)? = nil,
        patience: TimeInterval = 60,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                self.continuation = continuation
                self.accepts = accepts
                progressHandler = onProgress
                retries = 0
            }
            start(URLRequest(url: url, timeoutInterval: patience))
        }
    }

    private func start(_ request: URLRequest) {
        let didStart = lock.withLock {
            guard !isCancelled else { return false }
            let task = session.downloadTask(with: request)
            currentTask = task
            task.resume()
            return true
        }
        if !didStart { settle(.failure(CancellationError())) }
    }

    /// Hands the outcome to the caller. Whoever comes second finds nobody waiting, and gets false.
    @discardableResult
    private func settle(_ result: Result<URL, Error>) -> Bool {
        let waiting = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        waiting?.resume(with: result)
        return waiting != nil
    }

    private func isCurrent(_ task: URLSessionTask) -> Bool {
        lock.withLock { task === currentTask }
    }

    /// Ends the transfer with an error when its response can't be the audio asked for.
    private func refuseIfNeeded(_ task: URLSessionDownloadTask) -> Bool {
        guard let response = task.response else { return false }
        if let delay = ServerBusy.shortDelay(in: response), let request = task.originalRequest {
            let triesAgain = lock.withLock {
                guard retries < ServerBusy.maxRetries else { return false }
                retries += 1
                currentTask = nil
                return true
            }
            if triesAgain {
                task.cancel()
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.start(request)
                }
                return true
            }
        }
        let accepts = lock.withLock { self.accepts }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        let mime = response.mimeType?.lowercased() ?? ""
        let error: Error? = if status == 429 || status == 503 {
            URLError(.badServerResponse)
        } else if let accepts, !(200..<300).contains(status) || !accepts(response) {
            Refused()
        } else if !(200..<300).contains(status) || mime.contains("xml") || mime.contains("json") {
            // Subsonic servers report failures as an XML / JSON body. Kept, it would sit in
            // the cache as a song that doesn't play.
            URLError(.badServerResponse)
        } else {
            nil
        }
        guard let error else { return false }
        lock.withLock { currentTask = nil }
        task.cancel()
        settle(.failure(error))
        return true
    }

    /// Ends a transfer that is still running, and lets go of the session. Has to be called
    /// once the downloads are done as well, or neither is ever freed.
    func cancel() {
        lock.withLock { isCancelled = true }
        session.invalidateAndCancel()
        settle(.failure(CancellationError()))
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard isCurrent(downloadTask), !refuseIfNeeded(downloadTask) else { return }
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        lock.withLock { progressHandler }?(progress)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard isCurrent(downloadTask), !refuseIfNeeded(downloadTask) else { return }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let isTaken = settle(Result {
            try FileManager.default.copyItem(at: location, to: temp)
            return temp
        })
        // Cancelled just now, so nobody is left to use the file or clear it away.
        if !isTaken { try? FileManager.default.removeItem(at: temp) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, isCurrent(task) { settle(.failure(error)) }
    }
}

/// A server that has too much to do and says when to come back. Ampache answers this way
/// to a second request for the same song within a second.
enum ServerBusy {
    static let maxRetries = 2

    /// How long to wait before asking again, when that is short enough to be worth it.
    static func shortDelay(in response: URLResponse) -> TimeInterval? {
        guard let http = response as? HTTPURLResponse, http.statusCode == 429,
              let seconds = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init),
              (0...5).contains(seconds)
        else { return nil }
        return seconds + 0.1
    }
}
