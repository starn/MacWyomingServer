import Foundation

/// A single-consumer HTTP body. Suspend the data task when the PCM consumer falls behind.
/// Delegate callbacks and the consumer may run on different queues; all state is locked.
final class EchoMuseHTTPStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let highWaterBytes = 256 * 1024
    private static let lowWaterBytes = 64 * 1024
    private let lock = NSLock()
    private var session: URLSession?
    private var dataTask: URLSessionDataTask?
    private var queue: [Data] = []
    private var queuedBytes = 0
    private var suspended = false
    private var terminal: Result<Void, Error>?
    private var waiter: CheckedContinuation<Data?, Error>?

    init(url: URL) throws {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil,
              url.user == nil, url.password == nil else { throw EchoMuseFailure("Invalid media URL.") }
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30 // An idle connection, not a radio's total duration.
        configuration.timeoutIntervalForResource = 7 * 24 * 60 * 60
        configuration.urlCache = nil
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
        self.session = session
        var request = URLRequest(url: url)
        request.setValue("0", forHTTPHeaderField: "Icy-MetaData")
        let task = session.dataTask(with: request)
        dataTask = task
        task.resume()
    }

    func next() async throws -> Data? {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if !queue.isEmpty {
                    let data = queue.removeFirst()
                    queuedBytes -= data.count
                    if suspended && queuedBytes <= Self.lowWaterBytes {
                        suspended = false
                        dataTask?.resume()
                    }
                    lock.unlock()
                    continuation.resume(returning: data)
                } else if let terminal {
                    lock.unlock()
                    continuation.resume(with: terminal.map { nil })
                } else {
                    precondition(waiter == nil, "HTTP media streams have one consumer")
                    waiter = continuation
                    lock.unlock()
                }
            }
        } onCancel: { self.cancel() }
    }

    func cancel() { finish(.failure(CancellationError()), discard: true) }

    private func finish(_ result: Result<Void, Error>, discard: Bool = false) {
        lock.lock()
        // Explicit cancellation must discard any buffered tail even after HTTP EOF.
        if terminal == nil || discard { terminal = result }
        if discard { queue.removeAll(); queuedBytes = 0 }
        let waiter = self.waiter
        self.waiter = nil
        let session = self.session
        self.session = nil
        let task = dataTask
        dataTask = nil
        lock.unlock()
        waiter?.resume(with: result.map { nil })
        task?.cancel()
        session?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode),
              response.value(forHTTPHeaderField: "icy-metaint") == nil else {
            finish(.failure(EchoMuseFailure("Media server rejected the stream or sent unsupported ICY metadata.")))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        guard terminal == nil else { lock.unlock(); return }
        guard queuedBytes + data.count <= 1024 * 1024 else {
            lock.unlock()
            finish(.failure(EchoMuseFailure("HTTP media buffer limit exceeded.")), discard: true)
            return
        }
        let waiting = waiter
        waiter = nil
        // Bound each chunk passed to the audio parser as well as the queue itself.
        let pieces = stride(from: 0, to: data.count, by: 16 * 1024).map {
            Data(data[$0..<min($0 + 16 * 1024, data.count)])
        }
        let first = waiting == nil ? nil : pieces.first
        for piece in pieces.dropFirst(first == nil ? 0 : 1) {
            queue.append(piece)
            queuedBytes += piece.count
        }
        if !suspended && queuedBytes >= Self.highWaterBytes {
            suspended = true
            dataTask.suspend()
        }
        lock.unlock()
        if let waiting { waiting.resume(returning: first) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(error.map { .failure($0) } ?? .success(()))
    }

    /// Includes only application buffers, not URLSession's own transport buffers.
    var bufferedBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return queuedBytes
    }
}
