import Foundation

/// A plain SQLite file with the KakaoTalk tables the reader uses.
final class FixtureDatabase {
    let directory: URL
    let path: String

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("kakaocli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("kakao.db").path
        try create()
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func create() throws {
        try run("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE NTChatMessage(chatId INTEGER, logId INTEGER, authorId INTEGER, type INTEGER DEFAULT 1,
                message TEXT, sentAt INTEGER, PRIMARY KEY(chatId, logId));
            CREATE TABLE NTChatRoom(chatId INTEGER PRIMARY KEY, type INTEGER DEFAULT 0, linkId INTEGER DEFAULT 0,
                chatName TEXT, directChatMemberUserId INTEGER DEFAULT 0, activeMembersCount INTEGER DEFAULT 2,
                lastLogId INTEGER, lastUpdatedAt INTEGER DEFAULT 0, countOfNewMessage INTEGER DEFAULT 0, displayMemberIds BLOB);
            CREATE TABLE NTChatMeta(chatId INTEGER, type INTEGER, content TEXT);
            CREATE TABLE NTOpenLink(linkId INTEGER PRIMARY KEY, linkName TEXT);
            CREATE TABLE NTUser(userId INTEGER, linkId INTEGER, displayName TEXT, friendNickName TEXT, nickName TEXT,
                PRIMARY KEY(userId, linkId));
            CREATE TABLE NTChatContext(userId INTEGER);
            INSERT INTO NTChatContext VALUES(1);
            """)
    }

    /// Swap in a brand-new file at the same path, as KakaoTalk does when it rebuilds its database.
    func replace() throws {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: path + suffix) }
        try create()
    }

    func addMessage(_ logId: Int64, chat: Int64 = 1, author: Int64 = 2, text: String = "hi", type: Int = 1) throws {
        try run("INSERT INTO NTChatMessage VALUES(\(chat), \(logId), \(author), \(type), '\(text)', 1766000000);")
    }

    func run(_ sql: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = ["-cmd", ".timeout 3000", path, sql]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}
