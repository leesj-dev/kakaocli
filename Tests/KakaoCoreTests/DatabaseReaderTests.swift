import Foundation
import Testing
@testable import KakaoCore

private func openReader(_ db: FixtureDatabase) throws -> DatabaseReader {
    let reader = DatabaseReader(databasePath: db.path)
    try reader.open()
    return reader
}

@Test func openChatSendersUseTheirRoomProfile() throws {
    let db = try FixtureDatabase()
    try db.run("""
        INSERT INTO NTChatRoom(chatId, type, linkId) VALUES (1, 4, 77), (2, 1, 0);
        INSERT INTO NTUser VALUES (5, 77, '', NULL, '오픈닉'), (5, 88, '다른방', NULL, ''), (6, 0, '', '친구별명', '본명'), (1, 0, '나', NULL, NULL);
        """)
    try db.addMessage(10, chat: 1, author: 5, text: "needle")
    try db.addMessage(11, chat: 2, author: 6)
    try db.addMessage(12, chat: 1, author: 1)
    try db.addMessage(13, chat: 1, author: 999)

    let reader = try openReader(db)
    let synced = try reader.messagesSince(logId: 0, myUserId: 1)
    #expect(synced.map(\.senderName) == ["오픈닉", "친구별명", "나", nil])
    #expect(try reader.search(query: "needle").map(\.senderName) == ["오픈닉"])
    #expect(try reader.messages(chatId: 2).map(\.senderName) == ["친구별명"])
}

@Test func messagesSinceRespectsBoundsAndSkipsThePlaceholder() throws {
    let db = try FixtureDatabase()
    for id in [10, 20, 30, Int64.max] { try db.addMessage(id) }
    let reader = try openReader(db)
    #expect(try reader.messagesSince(logId: 10, myUserId: 1).map(\.logId) == [20, 30])
    #expect(try reader.messagesSince(logId: 0, upTo: 20, myUserId: 1).map(\.logId) == [10, 20])
    #expect(try reader.messagesSince(logId: 0, myUserId: 1, limit: 1).map(\.logId) == [10])
}

@Test func chatTypesAndNames() throws {
    let db = try FixtureDatabase()
    try db.run("""
        INSERT INTO NTChatRoom(chatId, type, linkId, lastUpdatedAt) VALUES (1, 0, 0, 5), (2, 4, 77, 4), (3, 5, 0, 3), (4, 2, 0, 2), (-1, 0, 0, 1);
        INSERT INTO NTOpenLink VALUES (77, '오픈방');
        """)
    let chats = try openReader(db).chats(limit: 10_000_000_000)
    #expect(chats.map(\.type) == [.direct, .openChat, .memo, .channel])
    #expect(chats.map(\.displayName) == ["(unknown)", "오픈방", "나와의 채팅", "(unknown)"])
}

@Test func rawQueryKeepsNullAndBlobApart() throws {
    let db = try FixtureDatabase()
    let row = try openReader(db).rawQuery("SELECT NULL, '', x'00ff'")[0]
    #expect(row[0] is NSNull)
    #expect(row[1] as? String == "")
    #expect(row[2] as? String == "AP8=")
}

@Test func failingQueryThrowsInsteadOfReturningPartialRows() throws {
    let db = try FixtureDatabase()
    let reader = try openReader(db)
    #expect(throws: KakaoError.self) {
        // The second row overflows, after the first one was already read.
        try reader.rawQuery("SELECT abs(v) FROM (SELECT 1 AS v UNION ALL SELECT -9223372036854775807 - 1)")
    }
}
