import Foundation

/// Posts new messages to a webhook URL as JSON.
public final class WebhookPublisher: @unchecked Sendable {
    private let url: URL
    private let session: URLSession

    public init(url: URL) {
        self.url = url
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        self.session = URLSession(configuration: config)
    }

    /// POST a batch of messages to the webhook. Returns true on 2xx response.
    public func publish(_ messages: [SyncMessage]) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let body = try? encoder.encode(messages) else { return false }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("kakaocli/\(kakaocliVersion)", forHTTPHeaderField: "User-Agent")
        request.httpBody = body

        nonisolated(unsafe) var success = false
        let semaphore = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { _, response, error in
            if error == nil, let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                success = true
            }
            semaphore.signal()
        }
        task.resume()
        semaphore.wait()
        return success
    }
}

/// Holds messages until the webhook accepts them, retrying with backoff and in order.
///
/// The watcher has already moved past these messages, so dropping them on a failed delivery would
/// lose them. The queue is capped so a dead endpoint cannot grow memory without bound.
public final class WebhookQueue {
    private let publish: ([SyncMessage]) -> Bool
    private let log: (String) -> Void
    private let now: () -> Date
    private let capacity: Int
    private let batchSize: Int
    private var pending: [SyncMessage] = []
    private var retryDelay: TimeInterval = 0
    private var nextAttempt = Date.distantPast

    public init(
        capacity: Int = 10_000,
        batchSize: Int = 500,
        now: @escaping () -> Date = { Date() },
        log: @escaping (String) -> Void,
        publish: @escaping ([SyncMessage]) -> Bool
    ) {
        self.capacity = capacity
        self.batchSize = batchSize
        self.now = now
        self.log = log
        self.publish = publish
    }

    public var pendingCount: Int { pending.count }

    public func enqueue(_ messages: [SyncMessage]) {
        pending += messages
        if pending.count > capacity {
            let dropped = pending.count - capacity
            pending.removeFirst(dropped)
            log("Warning: webhook queue full, dropped \(dropped) oldest message(s)")
        }
    }

    /// Deliver what is pending. Does nothing while waiting out the backoff after a failure.
    public func flush() {
        while !pending.isEmpty, now() >= nextAttempt {
            let batch = Array(pending.prefix(batchSize))
            if publish(batch) {
                pending.removeFirst(batch.count)
                retryDelay = 0
            } else {
                retryDelay = min(max(retryDelay * 2, 2), 60)
                nextAttempt = now().addingTimeInterval(retryDelay)
                log("Warning: webhook delivery failed; \(pending.count) message(s) queued, retrying in \(Int(retryDelay))s")
            }
        }
    }
}
