import Foundation

/// Downloads one file with a stall watchdog and byte-range resume.
///
/// Through the tunnel a single TCP flow can freeze for tens of seconds while the connection stays
/// open (the relay stops forwarding, nothing is reset). `URLSession` then just waits: its idle
/// timeout is 60 s and any trickle of bytes restarts it. Here, when no byte arrives for
/// `stallTimeout`, the attempt is cancelled with resume data and continued from the same offset
/// (HTTP `Range`) on a fresh connection, which takes a new path through the tunnel.
final class ResumableDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    struct Policy: Equatable {
        /// No byte for this long → the attempt is treated as stalled and restarted.
        var stallTimeout: TimeInterval = 15
        /// Attempts in total, the first one included.
        var maxAttempts: Int = 6
        /// Upper bound for the whole download, all attempts together.
        var totalTimeout: TimeInterval = 20 * 60
        /// Watchdog tick.
        var checkInterval: TimeInterval = 1
    }

    enum DownloadError: LocalizedError, Equatable {
        case stalledTooOften(attempts: Int)
        case totalTimeout
        case httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .stalledTooOften(let attempts):
                return L("Загрузка зависала %@ раз подряд — проверьте соединение или выберите другой сервер", "\(attempts)")
            case .totalTimeout:
                return L("Загрузка релиза заняла слишком много времени")
            case .httpStatus(let code):
                return L("Не удалось скачать релиз (HTTP %@)", "\(code)")
            }
        }
    }

    /// `URLError` codes after which the download is resumed instead of failed.
    static let retryableErrorCodes: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
        .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .resourceUnavailable,
    ]

    /// True when the last byte arrived more than `timeout` ago.
    static func isStalled(lastActivity: Date, now: Date, timeout: TimeInterval) -> Bool {
        now.timeIntervalSince(lastActivity) > timeout
    }

    static func isRetryable(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return retryableErrorCodes.contains(urlError.code)
    }

    private let policy: Policy
    private let onProgress: (Double) -> Void
    private let onRetry: (_ attempt: Int, _ maxAttempts: Int) -> Void
    private let throttle = DownloadProgressThrottle()
    private let queue = DispatchQueue(label: "vpnguard.resumable-download")
    private let delegateQueue: OperationQueue

    // State below is touched only on `queue` (the session's delegate queue runs on it too).
    private var session: URLSession?
    private var url: URL?
    private var currentTask: URLSessionDownloadTask?
    private var attempt = 0
    private var startedAt = Date()
    private var lastActivity = Date()
    private var watchdog: DispatchSourceTimer?
    private var finishedFile: URL?
    private var continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>?
    private var cancelRequested = false

    init(
        policy: Policy = Policy(),
        onProgress: @escaping (Double) -> Void,
        onRetry: @escaping (_ attempt: Int, _ maxAttempts: Int) -> Void = { _, _ in }
    ) {
        self.policy = policy
        self.onProgress = onProgress
        self.onRetry = onRetry
        let operationQueue = OperationQueue()
        operationQueue.maxConcurrentOperationCount = 1
        delegateQueue = operationQueue
        super.init()
        operationQueue.underlyingQueue = queue
    }

    /// Downloads `url` into a temporary file the caller owns (move or delete it).
    func download(from url: URL) async throws -> (URL, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(URL, HTTPURLResponse), Error>) in
                queue.async { self.begin(url: url, continuation: cont) }
            }
        } onCancel: {
            queue.async {
                self.cancelRequested = true
                self.finish(.failure(CancellationError()))
            }
        }
    }

    // MARK: - Attempts (on `queue`)

    private func begin(url: URL, continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>) {
        guard !cancelRequested else {
            continuation.resume(throwing: CancellationError())
            return
        }
        self.url = url
        self.continuation = continuation
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        // Backstop only: the watchdog restarts a silent attempt long before this fires.
        config.timeoutIntervalForRequest = max(policy.stallTimeout * 2, 30)
        config.timeoutIntervalForResource = policy.totalTimeout
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        startedAt = Date()
        startWatchdog()
        startAttempt(resumeData: nil)
    }

    private func startAttempt(resumeData: Data?) {
        guard continuation != nil, let session, let url else { return }
        attempt += 1
        lastActivity = Date()
        let task = resumeData.map { session.downloadTask(withResumeData: $0) } ?? session.downloadTask(with: url)
        currentTask = task
        task.resume()
    }

    /// Abandons the current attempt and starts the next one, resuming from the bytes already on disk.
    private func retry(resumeData: Data?) {
        guard continuation != nil else { return }
        guard attempt < policy.maxAttempts else {
            finish(.failure(DownloadError.stalledTooOften(attempts: attempt)))
            return
        }
        onRetry(attempt + 1, policy.maxAttempts)
        startAttempt(resumeData: resumeData)
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + policy.checkInterval, repeating: policy.checkInterval)
        timer.setEventHandler { [weak self] in self?.checkStall() }
        watchdog = timer
        timer.resume()
    }

    private func checkStall() {
        guard continuation != nil, let task = currentTask else { return }
        let now = Date()
        if now.timeIntervalSince(startedAt) > policy.totalTimeout {
            finish(.failure(DownloadError.totalTimeout))
            return
        }
        guard Self.isStalled(lastActivity: lastActivity, now: now, timeout: policy.stallTimeout) else { return }
        // Detach first so this task's own completion (NSURLErrorCancelled) is ignored.
        currentTask = nil
        task.cancel(byProducingResumeData: { [weak self] data in
            self?.queue.async { self?.retry(resumeData: data) }
        })
    }

    private func finish(_ result: Result<(URL, HTTPURLResponse), Error>) {
        guard let continuation else { return }
        self.continuation = nil
        watchdog?.cancel()
        watchdog = nil
        currentTask?.cancel()
        currentTask = nil
        session?.invalidateAndCancel()
        session = nil
        if case .failure = result, let file = finishedFile {
            try? FileManager.default.removeItem(at: file)
        }
        continuation.resume(with: result)
    }

    // MARK: - URLSessionDownloadDelegate (delivered on `queue`)

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard downloadTask === currentTask else { return }
        lastActivity = Date()
        if let fraction = throttle.fraction(written: totalBytesWritten, expected: totalBytesExpectedToWrite) {
            onProgress(fraction)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        guard downloadTask === currentTask else { return }
        lastActivity = Date()
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard downloadTask === currentTask else { return }
        // `location` is deleted when this callback returns: move it somewhere we own.
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-download-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: location, to: target)
            finishedFile = target
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === currentTask else { return }
        currentTask = nil
        if let error {
            if Self.isRetryable(error) {
                let resumeData = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                retry(resumeData: resumeData)
            } else {
                finish(.failure(error))
            }
            return
        }
        guard let http = task.response as? HTTPURLResponse else {
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            finish(.failure(DownloadError.httpStatus(http.statusCode)))
            return
        }
        guard let file = finishedFile else {
            finish(.failure(URLError(.cannotCreateFile)))
            return
        }
        if let fraction = throttle.fraction(written: 1, expected: 1) { onProgress(fraction) }
        finishedFile = nil
        finish(.success((file, http)))
    }
}

/// Throttles download progress: URLSession reports every few KB, and forwarding each one
/// floods the main actor with thousands of hops.
final class DownloadProgressThrottle: @unchecked Sendable {
    static let minimumStep: Double = 0.005

    private let lock = NSLock()
    private var lastReported: Double = 0

    /// Returns the fraction to report, or nil when it is not at least `minimumStep` ahead (100% always passes).
    func fraction(written: Int64, expected: Int64) -> Double? {
        guard expected > 0 else { return nil }
        let fraction = min(1.0, max(0.0, Double(written) / Double(expected)))
        lock.lock(); defer { lock.unlock() }
        guard fraction >= 1.0 ? lastReported < 1.0 : fraction - lastReported >= Self.minimumStep else { return nil }
        lastReported = fraction
        return fraction
    }
}
