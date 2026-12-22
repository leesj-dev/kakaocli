import Foundation

/// Decides which rows of the message table still have to be emitted.
///
/// `logId` order is not commit order: after a reconnect KakaoTalk can store a chat's newest message
/// first and fill in the older ones later. A plain high-water mark would skip those for good, so
/// the tracker also remembers what it has seen in a trailing window. Re-reading that window then
/// yields late arrivals and messages whose content changed (deleted, sender renamed).
struct SyncTracker {
    /// `logId >> 23` counts milliseconds, so a time span maps to a fixed `logId` span.
    static func logIdSpan(_ interval: TimeInterval) -> Int64 {
        let span = max(0, interval) * 1000 * Double(1 << 23)
        return span >= Double(Int64.max) ? Int64.max : Int64(span)
    }

    /// Messages at or below this ID are never emitted.
    let floor: Int64
    let window: Int64
    /// Highest ID handled so far.
    private(set) var cursor: Int64
    private var seen: [Int64: Int] = [:]
    private var pruneThreshold = 20_000

    init(startAfter logId: Int64, window: TimeInterval) {
        floor = logId
        cursor = logId
        self.window = Self.logIdSpan(window)
    }

    /// The trailing window is `rescanStart < logId <= cursor`.
    var rescanStart: Int64 {
        max(floor, cursor > window ? cursor - window : 0)
    }

    /// Returns the messages that are new or changed, and records them as seen.
    mutating func accept(_ messages: [SyncMessage]) -> [SyncMessage] {
        var fresh: [SyncMessage] = []
        for message in messages where message.logId > floor && message.logId < Int64.max {
            let fingerprint = message.contentFingerprint
            if seen.updateValue(fingerprint, forKey: message.logId) != fingerprint {
                fresh.append(message)
            }
            cursor = max(cursor, message.logId)
        }
        if seen.count > pruneThreshold {
            let start = rescanStart
            seen = seen.filter { $0.key > start }
            pruneThreshold = max(20_000, seen.count * 2)
        }
        return fresh
    }
}

extension SyncMessage {
    /// Covers what a consumer stores per message. The chat name is left out: a rename would
    /// otherwise re-emit every recent message of that chat.
    var contentFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(chatId)
        hasher.combine(senderId)
        hasher.combine(senderName)
        hasher.combine(text)
        hasher.combine(messageType)
        hasher.combine(timestamp)
        return hasher.finalize()
    }
}
