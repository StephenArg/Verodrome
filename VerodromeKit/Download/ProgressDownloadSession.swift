import Foundation

/// Downloads a single remote file while reporting byte progress via a continuation.
final class ProgressDownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private var progressHandler: (@Sendable (Double) -> Void)?
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession!
    private let lock = NSLock()
    /// Guarded by `lock`: a session that has been torn down can't take new requests.
    private var isCancelled = false
    private var retries = 0
    /// The transfer whose callbacks count, when a refused one is followed by another.
    private var currentTask: URLSessionDownloadTask?
    private var accepts: (@Sendable (URLResponse) -> Bool)?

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
        self.accepts = accepts
        progressHandler = onProgress
        retries = 0
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            if lock.withLock({ isCancelled }) {
                continuation.resume(throwing: CancellationError())
                self.continuation = nil
                return
            }
            start(URLRequest(url: url, timeoutInterval: patience))
        }
    }

    private func start(_ request: URLRequest) {
        lock.withLock {
            guard !isCancelled else { return }
            let task = session.downloadTask(with: request)
            currentTask = task
            task.resume()
        }
    }

    /// Ends the transfer with an error when its response can't be the audio asked for.
    private func refuseIfNeeded(_ task: URLSessionDownloadTask) -> Bool {
        guard let response = task.response else { return false }
        if retries < ServerBusy.maxRetries, let delay = ServerBusy.shortDelay(in: response),
           let request = task.originalRequest {
            retries += 1
            currentTask = nil
            task.cancel()
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.start(request)
            }
            return true
        }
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
        currentTask = nil
        task.cancel()
        continuation?.resume(throwing: error)
        continuation = nil
        return true
    }

    /// Tears down the underlying session so a force-quit / offline flip doesn't leave
    /// URLSession work holding the process open.
    func cancel() {
        lock.withLock { isCancelled = true }
        session.invalidateAndCancel()
        if let continuation {
            continuation.resume(throwing: CancellationError())
            self.continuation = nil
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard downloadTask === currentTask, !refuseIfNeeded(downloadTask) else { return }
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        progressHandler?(progress)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard downloadTask === currentTask, !refuseIfNeeded(downloadTask) else { return }
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.copyItem(at: location, to: temp)
            continuation?.resume(returning: temp)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, task === currentTask {
            continuation?.resume(throwing: error)
            continuation = nil
        }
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
