import Foundation
import Testing
@testable import KakaoCore

private func message(_ id: Int64, text: String = "hi", sender: String? = nil, type: Int = 1, chatName: String? = nil) -> SyncMessage {
    SyncMessage(type: "message", logId: id, chatId: 1, chatName: chatName, senderId: 2, senderName: sender,
                text: text, messageType: type, timestamp: "2026-12-22T00:00:00Z", isFromMe: false)
}

@Test func trackerEmitsLateAndChangedMessagesOnce() {
    var tracker = SyncTracker(startAfter: 5, window: 3600)
    #expect(tracker.accept([message(10), message(30)]).map(\.logId) == [10, 30])
    #expect(tracker.cursor == 30)
    // 20 was stored after 30; 4 is below the requested start.
    #expect(tracker.accept([message(4), message(10), message(20), message(30)]).map(\.logId) == [20])
    #expect(tracker.cursor == 30)
    #expect(tracker.accept([message(10), message(20, type: 16385), message(30, sender: "새이름")]).map(\.logId) == [20, 30])
    #expect(tracker.accept([message(10, chatName: "renamed"), message(20, type: 16385)]).isEmpty)
    #expect(tracker.accept([message(Int64.max)]).isEmpty)
}

@Test func trackerWindowFollowsLogIdTime() {
    // Two KakaoTalk messages sent 74 seconds apart.
    #expect(abs((4001057349253636097 - 4001056731005442049) - SyncTracker.logIdSpan(74)) < SyncTracker.logIdSpan(1))
    var tracker = SyncTracker(startAfter: 0, window: 10)
    _ = tracker.accept([message(SyncTracker.logIdSpan(100))])
    #expect(tracker.rescanStart == SyncTracker.logIdSpan(100) - SyncTracker.logIdSpan(10))
    #expect(SyncTracker.logIdSpan(.infinity) == Int64.max)
}

/// Runs a watcher and applies one step after each poll; stops when the steps run out.
private func watch(
    _ db: FixtureDatabase, since: Int64?, batchSize: Int = 500, steps: [() throws -> Void],
    verify: @escaping () throws -> Void = {}
) throws -> [[Int64]] {
    let watcher = DatabaseWatcher(
        databasePath: db.path, key: nil, startFromLogId: since,
        options: .init(pollInterval: 0.01, rescanInterval: 0.001, batchSize: batchSize, maxConsecutiveFailures: 3),
        verifySource: verify
    )
    var emitted: [[Int64]] = [[]]
    var remaining = steps
    var failure: Error?
    try watcher.watch(
        onMessages: { emitted[emitted.count - 1] += $0.map(\.logId) },
        onError: { failure = $0 },
        onPoll: {
            guard !remaining.isEmpty else { return watcher.stop() }
            emitted.append([])
            do { try remaining.removeFirst()() } catch { failure = error }
        }
    )
    if let failure { throw failure }
    return emitted
}

@Test func watcherPicksUpMessagesStoredOutOfOrder() throws {
    let db = try FixtureDatabase()
    try db.addMessage(10)
    let emitted = try watch(db, since: 1, steps: [
        { try db.addMessage(30) },
        { try db.addMessage(20) },
        { try db.run("UPDATE NTChatMessage SET type = 16385 WHERE logId = 10") },
    ])
    #expect(emitted == [[10], [30], [20], [10]])
}

@Test func watcherFollowsAReplacedDatabaseFile() throws {
    let db = try FixtureDatabase()
    try db.addMessage(30)
    let emitted = try watch(db, since: 1, steps: [
        { try db.replace(); try db.addMessage(20); try db.addMessage(40) },
    ])
    #expect(emitted[0] == [30])
    #expect(Set(emitted[1]) == [20, 40])
}

@Test func watcherWithoutStartEmitsOnlyWhatArrivesLater() throws {
    let db = try FixtureDatabase()
    try db.addMessage(10)
    try db.addMessage(30)
    let emitted = try watch(db, since: nil, steps: [{ try db.addMessage(20) }, { try db.addMessage(40) }])
    #expect(emitted == [[], [20], [40]])
}

@Test func watcherPagesThroughABacklog() throws {
    let db = try FixtureDatabase()
    for id in 1...7 { try db.addMessage(Int64(id)) }
    #expect(try watch(db, since: 0, batchSize: 3, steps: [{}, {}, {}]).flatMap { $0 } == Array(1...7))

    var caughtUp: [Int64] = []
    try DatabaseWatcher(databasePath: db.path, key: nil, startFromLogId: 2, options: .init(batchSize: 2))
        .catchUp { caughtUp += $0.map(\.logId) }
    #expect(caughtUp == Array(3...7))
}

@Test func watcherGivesUpWhenTheDatabaseStaysUnreadable() {
    let watcher = DatabaseWatcher(databasePath: "/nonexistent/kakao.db", key: nil, startFromLogId: 1,
                                  options: .init(pollInterval: 0.01, maxConsecutiveFailures: 3))
    var errors = 0
    #expect(throws: KakaoError.self) { try watcher.watch(onMessages: { _ in }, onError: { _ in errors += 1 }) }
    #expect(errors == 3)
}

@Test func watcherStopsWhenTheAccountChanges() throws {
    let db = try FixtureDatabase()
    #expect(throws: KakaoError.self) {
        _ = try watch(db, since: 1, steps: [{}, {}, {}], verify: { throw KakaoError.accountChanged })
    }
}

@Test func webhookQueueRetriesInOrderWithBackoff() {
    var now = Date(timeIntervalSince1970: 0)
    var accepts = false
    var attempts = 0
    var delivered: [Int64] = []
    let queue = WebhookQueue(capacity: 4, batchSize: 2, now: { now }, log: { _ in }) { batch in
        attempts += 1
        if accepts { delivered += batch.map(\.logId) }
        return accepts
    }
    queue.enqueue([message(1), message(2), message(3)])
    queue.flush()
    queue.flush()
    #expect(attempts == 1)
    queue.enqueue([message(4), message(5)])
    #expect(queue.pendingCount == 4)
    accepts = true
    now += 3
    queue.flush()
    #expect(delivered == [2, 3, 4, 5])
    #expect(queue.pendingCount == 0)
}
