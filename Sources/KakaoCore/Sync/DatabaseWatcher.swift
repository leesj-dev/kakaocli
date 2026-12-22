import Foundation

/// Watches the KakaoTalk database for new messages by polling.
///
/// Each poll emits messages above the high-water mark. Every `rescanInterval` it also re-reads the
/// trailing `rescanWindow` to pick up messages that were stored late or changed; see `SyncTracker`.
/// The same `logId` can therefore be emitted again when its content changed.
public final class DatabaseWatcher: @unchecked Sendable {
    public struct Options: Sendable {
        public var pollInterval: TimeInterval
        public var rescanInterval: TimeInterval
        public var rescanWindow: TimeInterval
        public var batchSize: Int
        /// `watch` gives up after this many failed polls in a row so a supervisor can restart it.
        public var maxConsecutiveFailures: Int

        public init(
            pollInterval: TimeInterval = 2,
            rescanInterval: TimeInterval = 60,
            rescanWindow: TimeInterval = 7 * 86_400,
            batchSize: Int = 500,
            maxConsecutiveFailures: Int = 10
        ) {
            self.pollInterval = pollInterval
            self.rescanInterval = rescanInterval
            self.rescanWindow = rescanWindow
            self.batchSize = batchSize
            self.maxConsecutiveFailures = maxConsecutiveFailures
        }
    }

    private let databasePath: String
    private let key: String?
    private let options: Options
    private let startFromLogId: Int64?
    /// Throws when the watched database is no longer the right one, e.g. after an account switch.
    private let verifySource: () throws -> Void

    private var running = false
    private var tracker: SyncTracker?
    private var nextRescan = Date.distantPast
    /// Kept open across polls — opening runs SQLCipher's key derivation, which is too costly per poll.
    private var reader: DatabaseReader?
    private var openedFile: FileIdentity?
    private var myUserId: Int64 = 0

    /// - Parameter startFromLogId: Emit everything after this ID. Without it, only messages stored
    ///   after watching starts are emitted.
    public init(
        databasePath: String,
        key: String?,
        startFromLogId: Int64? = nil,
        options: Options = Options(),
        verifySource: @escaping () throws -> Void = {}
    ) {
        self.databasePath = databasePath
        self.key = key
        self.startFromLogId = startFromLogId
        self.options = options
        self.verifySource = verifySource
    }

    /// Emit every message after `startFromLogId` that is stored right now, then return.
    public func catchUp(onMessages: ([SyncMessage]) -> Void) throws {
        defer { closeReader() }
        let reader = try openReader()
        var position = startFromLogId ?? 0
        while true {
            let batch = try reader.messagesSince(logId: position, myUserId: myUserId, limit: options.batchSize)
            guard let last = batch.last else { return }
            onMessages(batch)
            position = last.logId
        }
    }

    /// Start watching. Blocks the calling thread until `stop()` is called.
    ///
    /// `onError` sees every failed poll. Throws once polling keeps failing, or as soon as
    /// `verifySource` throws. `onPoll` runs after every poll, whether or not there were messages.
    public func watch(
        onMessages: ([SyncMessage]) -> Void,
        onError: (Error) -> Void,
        onPoll: () -> Void = {}
    ) throws {
        running = true
        defer { closeReader() }
        var failures = 0

        while running {
            var hasBacklog = false
            do {
                hasBacklog = try poll(onMessages)
                failures = 0
            } catch KakaoError.accountChanged {
                throw KakaoError.accountChanged
            } catch {
                closeReader()
                onError(error)
                failures += 1
                if failures >= options.maxConsecutiveFailures { throw error }
            }
            onPoll()
            if running && !hasBacklog { Thread.sleep(forTimeInterval: options.pollInterval) }
        }
    }

    public func stop() {
        running = false
    }

    // MARK: - Private

    /// Returns true when more unread messages are waiting, so the caller should not sleep.
    private func poll(_ onMessages: ([SyncMessage]) -> Void) throws -> Bool {
        let reader = try openReader()

        if tracker == nil {
            if let startFromLogId {
                tracker = SyncTracker(startAfter: startFromLogId, window: options.rescanWindow)
            } else {
                // Remember what is already stored, so only what arrives from now on is emitted.
                let newest = try reader.maxLogId()
                let start = max(0, newest - min(newest, SyncTracker.logIdSpan(options.rescanWindow)))
                var seeded = SyncTracker(startAfter: start, window: options.rescanWindow)
                try forEachBatch(reader, after: start, upTo: newest) { _ = seeded.accept($0) }
                tracker = seeded
            }
            nextRescan = Date().addingTimeInterval(options.rescanInterval)
        }

        let batch = try reader.messagesSince(
            logId: tracker!.cursor, myUserId: myUserId, limit: options.batchSize
        )
        emit(batch, onMessages)
        if batch.count == options.batchSize { return true }

        if Date() >= nextRescan {
            try verifySource()
            try forEachBatch(reader, after: tracker!.rescanStart, upTo: tracker!.cursor) { emit($0, onMessages) }
            nextRescan = Date().addingTimeInterval(options.rescanInterval)
        }
        return false
    }

    private func emit(_ messages: [SyncMessage], _ onMessages: ([SyncMessage]) -> Void) {
        let fresh = tracker!.accept(messages)
        if !fresh.isEmpty { onMessages(fresh) }
    }

    private func forEachBatch(
        _ reader: DatabaseReader, after start: Int64, upTo end: Int64, _ body: ([SyncMessage]) -> Void
    ) throws {
        var position = start
        while position < end {
            let batch = try reader.messagesSince(
                logId: position, upTo: end, myUserId: myUserId, limit: options.batchSize
            )
            guard let last = batch.last else { return }
            body(batch)
            position = last.logId
        }
    }

    /// SQLite keeps reading a deleted file without any error, so compare the file on disk with the
    /// one that was opened.
    private func openReader() throws -> DatabaseReader {
        let current = FileIdentity(path: databasePath)
        if let reader, current == openedFile { return reader }

        let isReplacement = reader != nil
        closeReader()
        let newReader = DatabaseReader(databasePath: databasePath)
        try newReader.open(key: key)
        myUserId = try newReader.myUserId()
        reader = newReader
        openedFile = current
        // A replaced database may hold messages below the high-water mark.
        if isReplacement { nextRescan = .distantPast }
        return newReader
    }

    private func closeReader() {
        reader?.close()
        reader = nil
        openedFile = nil
    }

    private struct FileIdentity: Equatable {
        let device: dev_t
        let inode: ino_t

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }
}

/// A message event emitted by the watcher, designed for JSON serialization.
public struct SyncMessage: Sendable, Encodable {
    public let type: String
    public let logId: Int64
    public let chatId: Int64
    public let chatName: String?
    public let senderId: Int64
    public let senderName: String?
    public let text: String?
    public let messageType: Int
    public let timestamp: String
    public let isFromMe: Bool

    enum CodingKeys: String, CodingKey {
        case type
        case logId = "log_id"
        case chatId = "chat_id"
        case chatName = "chat_name"
        case senderId = "sender_id"
        case senderName = "sender"
        case text
        case messageType = "message_type"
        case timestamp
        case isFromMe = "is_from_me"
    }
}
