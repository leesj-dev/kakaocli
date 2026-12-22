import CSQLCipher
import Foundation

/// Reads KakaoTalk's encrypted SQLite database using SQLCipher.
public final class DatabaseReader: @unchecked Sendable {
    private var db: OpaquePointer?
    public let databasePath: String
    /// The key the database was opened with.
    public private(set) var openedKey: String?

    public init(databasePath: String) {
        self.databasePath = databasePath
    }

    deinit {
        close()
    }

    /// Open the database. If a key is provided, attempts PRAGMA key (requires SQLCipher).
    /// Tries cipher compatibility modes 3 and 4 (for newer KakaoTalk versions).
    public func open(key: String? = nil) throws {
        guard FileManager.default.fileExists(atPath: databasePath) else {
            throw KakaoError.databaseNotFound(databasePath)
        }

        if let key {
            // Try compatibility mode 3 first (legacy), then 4 (newer versions)
            let compatModes = [3, 4]
            for compat in compatModes {
                // Close previous attempt if any
                if db != nil { sqlite3_close(db); db = nil }

                let result = sqlite3_open_v2(
                    databasePath, &db,
                    SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil
                )
                guard result == SQLITE_OK else {
                    let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
                    throw KakaoError.databaseOpenFailed(msg)
                }

                sqlite3_busy_timeout(db, Self.busyTimeoutMs)

                do {
                    try exec("PRAGMA cipher_default_compatibility = \(compat)")
                    let escapedKey = key.replacingOccurrences(of: "'", with: "''")
                    try exec("PRAGMA KEY='\(escapedKey)'")
                    try exec("SELECT count(*) FROM sqlite_master")
                    openedKey = key
                    return // success
                } catch {
                    continue
                }
            }
            throw KakaoError.databaseOpenFailed(
                "PRAGMA key failed with all cipher compatibility modes — " +
                "database is encrypted and key may be wrong, or SQLCipher may not be linked. " +
                "Install via: brew install sqlcipher"
            )
        } else {
            let result = sqlite3_open_v2(
                databasePath, &db,
                SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil
            )
            guard result == SQLITE_OK else {
                let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
                throw KakaoError.databaseOpenFailed(msg)
            }
            sqlite3_busy_timeout(db, Self.busyTimeoutMs)
        }
    }

    /// How long a read waits for KakaoTalk to finish a write or checkpoint.
    private static let busyTimeoutMs: Int32 = 3000

    /// Try opening the database with a key. Returns true if the key is valid.
    public func tryOpen(key: String) -> Bool {
        do {
            try open(key: key)
            return true
        } catch {
            close()
            return false
        }
    }

    public func close() {
        if let db {
            sqlite3_close(db)
        }
        db = nil
    }

    // MARK: - Queries

    /// List all chat rooms.
    public func chats(limit: Int = 50) throws -> [Chat] {
        let sql = """
            SELECT r.chatId, r.type, r.chatName, r.activeMembersCount,
                   r.lastLogId, r.lastUpdatedAt, r.countOfNewMessage,
                   u.displayName, u.friendNickName, u.nickName,
                   r.displayMemberIds,
                   m.content,
                   o.linkName,
                   COALESCE(r.linkId, 0)
            FROM NTChatRoom r
            LEFT JOIN NTUser u ON r.directChatMemberUserId = u.userId AND u.linkId = 0
            LEFT JOIN NTChatMeta m ON r.chatId = m.chatId AND m.type = 3
            LEFT JOIN NTOpenLink o ON r.linkId = o.linkId
            WHERE r.chatId != -1
            ORDER BY r.lastUpdatedAt DESC
            LIMIT ?
            """
        let userNames = loadUserNames()
        return try query(sql, bind: [.int(limit)]) { row in
            let chatName = nonEmpty(row.string(2))
            let groupTitle = nonEmpty(row.string(11))
            let openLinkName = nonEmpty(row.string(12))
            let directName = nonEmpty(row.string(7)) ?? nonEmpty(row.string(8)) ?? nonEmpty(row.string(9))
            let memberName = resolveDisplayMemberNames(row.blob(10), userNames: userNames)
            let type = Chat.ChatType.from(rawInt: row.int(1), linkId: row.int64(13))
            let name = chatName ?? groupTitle ?? openLinkName ?? directName ?? memberName
                ?? (type == .memo ? "나와의 채팅" : Chat.unknownName)

            return Chat(
                id: row.int64(0),
                type: type,
                rawType: row.int(1),
                displayName: name,
                memberCount: row.int(3),
                lastMessageId: row.optionalInt64(4),
                lastMessageAt: row.optionalKakaoDate(5),
                unreadCount: row.int(6)
            )
        }
    }

    private func nonEmpty(_ s: String?) -> String? {
        guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
            return nil
        }
        return s
    }

    private func loadUserNames() -> [Int64: String] {
        let sql = "SELECT userId, displayName, friendNickName, nickName FROM NTUser WHERE linkId = 0"
        var map: [Int64: String] = [:]
        _ = try? query(sql, bind: []) { row -> Void in
            let uid = row.int64(0)
            if let name = nonEmpty(row.string(1)) ?? nonEmpty(row.string(2)) ?? nonEmpty(row.string(3)) {
                map[uid] = name
            }
        }
        return map
    }

    private func resolveDisplayMemberNames(_ blob: Data?, userNames: [Int64: String]) -> String? {
        guard let blob, !blob.isEmpty,
              let plist = try? PropertyListSerialization.propertyList(from: blob, options: [], format: nil),
              let arr = plist as? [Any] else {
            return nil
        }
        var names: [String] = []
        for item in arr {
            let uid: Int64?
            if let n = item as? NSNumber {
                uid = n.int64Value
            } else {
                uid = nil
            }
            if let uid, let name = userNames[uid], !name.isEmpty {
                names.append(name)
            }
        }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    /// Open-chat participants only have a profile under the room's `linkId`; everyone else is stored
    /// under `linkId = 0`. Both joins hit the `(userId, linkId)` primary key, so neither adds rows.
    /// Requires `NTChatMessage m` and `NTChatRoom r` in the query.
    private static let senderJoins = """
        LEFT JOIN NTUser su ON su.userId = m.authorId AND su.linkId = r.linkId AND r.linkId != 0
        LEFT JOIN NTUser su0 ON su0.userId = m.authorId AND su0.linkId = 0
        """
    private static let senderNameColumn = """
        COALESCE(NULLIF(su.displayName, ''), NULLIF(su.friendNickName, ''), NULLIF(su.nickName, ''),
                 NULLIF(su0.displayName, ''), NULLIF(su0.friendNickName, ''), NULLIF(su0.nickName, ''))
        """

    /// Get messages for a chat, optionally filtered by time.
    public func messages(chatId: Int64? = nil, since: Date? = nil, limit: Int = 50) throws -> [Message] {
        var conditions: [String] = []
        var bindings: [SQLValue] = []

        if let chatId {
            conditions.append("m.chatId = ?")
            bindings.append(.int64(chatId))
        }
        if let since {
            // KakaoTalk stores timestamps as seconds since epoch
            conditions.append("m.sentAt >= ?")
            bindings.append(.int64(Int64(since.timeIntervalSince1970)))
        }

        let where_ = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")

        let sql = """
            SELECT m.logId, m.chatId, m.authorId,
                   \(Self.senderNameColumn) as senderName,
                   m.message, m.type, m.sentAt
            FROM NTChatMessage m
            LEFT JOIN NTChatRoom r ON m.chatId = r.chatId
            \(Self.senderJoins)
            \(where_)
            ORDER BY m.sentAt DESC
            LIMIT ?
            """
        bindings.append(.int(limit))

        let myUserId = try self.myUserId()
        return try query(sql, bind: bindings) { row in
            Message(
                id: row.int64(0),
                chatId: row.int64(1),
                senderId: row.int64(2),
                senderName: row.string(3),
                text: row.string(4),
                type: Message.MessageType(rawValue: row.int(5)),
                createdAt: row.kakaoDate(6),
                isFromMe: row.int64(2) == myUserId
            )
        }
    }

    /// Full-text search across messages.
    public func search(query: String, limit: Int = 20) throws -> [Message] {
        let sql = """
            SELECT m.logId, m.chatId, m.authorId,
                   \(Self.senderNameColumn) as senderName,
                   m.message, m.type, m.sentAt
            FROM NTChatMessage m
            LEFT JOIN NTChatRoom r ON m.chatId = r.chatId
            \(Self.senderJoins)
            WHERE m.message LIKE ?
            ORDER BY m.sentAt DESC
            LIMIT ?
            """
        let myUserId = try self.myUserId()
        return try self.query(sql, bind: [.string("%\(query)%"), .int(limit)]) { row in
            Message(
                id: row.int64(0),
                chatId: row.int64(1),
                senderId: row.int64(2),
                senderName: row.string(3),
                text: row.string(4),
                type: Message.MessageType(rawValue: row.int(5)),
                createdAt: row.kakaoDate(6),
                isFromMe: row.int64(2) == myUserId
            )
        }
    }

    /// Get the logged-in user's ID from NTChatContext.
    public func myUserId() throws -> Int64 {
        let results = try query("SELECT userId FROM NTChatContext LIMIT 1", bind: []) { row in
            row.int64(0)
        }
        return results.first ?? 0
    }

    /// Get the maximum logId in the messages table (used by DatabaseWatcher).
    /// Excludes sentinel values such as Int64.max that KakaoTalk temporarily assigns to unsent messages.
    public func maxLogId() throws -> Int64 {
        let results = try query(
            "SELECT MAX(logId) FROM NTChatMessage WHERE logId > 0 AND logId < \(Int64.max)",
            bind: []
        ) { row in
            row.optionalInt64(0)
        }
        return results.first.flatMap { $0 } ?? 0
    }

    /// Get up to `limit` messages with `logId < id <= upTo`, oldest first.
    /// Returns SyncMessage structs suitable for JSON streaming.
    public func messagesSince(
        logId: Int64, upTo: Int64 = Int64.max - 1, myUserId: Int64, limit: Int = 500
    ) throws -> [SyncMessage] {
        let sql = """
            SELECT m.logId, m.chatId,
                   COALESCE(NULLIF(r.chatName, ''), NULLIF(cm.content, ''), NULLIF(o.linkName, ''), NULLIF(u.displayName, ''), NULLIF(u.friendNickName, ''), NULLIF(u.nickName, '')) as chatName,
                   m.authorId,
                   \(Self.senderNameColumn) as senderName,
                   m.message, m.type, m.sentAt
            FROM NTChatMessage m
            LEFT JOIN NTChatRoom r ON m.chatId = r.chatId
            LEFT JOIN NTChatMeta cm ON r.chatId = cm.chatId AND cm.type = 3
            LEFT JOIN NTOpenLink o ON r.linkId = o.linkId
            LEFT JOIN NTUser u ON r.directChatMemberUserId = u.userId AND u.linkId = 0
            \(Self.senderJoins)
            WHERE m.logId > ? AND m.logId <= ? AND m.logId < \(Int64.max)
            ORDER BY m.logId ASC
            LIMIT ?
            """
        let formatter = ISO8601DateFormatter()
        return try query(sql, bind: [.int64(logId), .int64(upTo), .int(limit)]) { row in
            SyncMessage(
                type: "message",
                logId: row.int64(0),
                chatId: row.int64(1),
                chatName: row.string(2),
                senderId: row.int64(3),
                senderName: row.string(4),
                text: row.string(5),
                messageType: row.int(6),
                timestamp: formatter.string(from: row.kakaoDate(7)),
                isFromMe: row.int64(3) == myUserId
            )
        }
    }

    /// Run an arbitrary read-only SQL query and return results as arrays of Any.
    public func rawQuery(_ sql: String) throws -> [[Any]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            throw KakaoError.sqlError("prepare: \(msg)")
        }
        defer { sqlite3_finalize(stmt) }

        let colCount = sqlite3_column_count(stmt)
        var results: [[Any]] = []
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            var row: [Any] = []
            for i in 0..<colCount {
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER:
                    row.append(sqlite3_column_int64(stmt, i))
                case SQLITE_FLOAT:
                    row.append(sqlite3_column_double(stmt, i))
                case SQLITE_TEXT:
                    row.append(String(cString: sqlite3_column_text(stmt, i)))
                case SQLITE_BLOB:
                    // Base64 so binary columns (e.g. NTChatRoom.displayMemberIds) survive JSON.
                    let count = Int(sqlite3_column_bytes(stmt, i))
                    let data = sqlite3_column_blob(stmt, i).map { Data(bytes: $0, count: count) } ?? Data()
                    row.append(data.base64EncodedString())
                default:
                    row.append(NSNull())
                }
            }
            results.append(row)
            status = sqlite3_step(stmt)
        }
        try checkFinished(status)
        return results
    }

    /// Discover the actual database schema.
    public func schema() throws -> [(name: String, sql: String)] {
        try query(
            "SELECT name, sql FROM sqlite_master WHERE type='table' ORDER BY name",
            bind: []
        ) { row in
            (name: row.string(0) ?? "", sql: row.string(1) ?? "")
        }
    }

    // MARK: - SQLite Helpers

    enum SQLValue {
        case int(Int)
        case int64(Int64)
        case double(Double)
        case string(String)
        case null
    }

    private func exec(_ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if result != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(errMsg)
            throw KakaoError.sqlError(msg)
        }
    }

    private func query<T>(_ sql: String, bind: [SQLValue], transform: (Row) -> T) throws -> [T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            throw KakaoError.sqlError("prepare: \(msg)")
        }
        defer { sqlite3_finalize(stmt) }

        for (i, value) in bind.enumerated() {
            let idx = Int32(i + 1)
            switch value {
            case .int(let v): sqlite3_bind_int64(stmt, idx, Int64(v))
            case .int64(let v): sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            case .string(let v): sqlite3_bind_text(stmt, idx, v, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }

        var results: [T] = []
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            results.append(transform(Row(stmt: stmt!)))
            status = sqlite3_step(stmt)
        }
        try checkFinished(status)
        return results
    }

    /// A read that stops on anything but SQLITE_DONE is incomplete, not merely short.
    private func checkFinished(_ status: Int32) throws {
        guard status == SQLITE_DONE else {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            throw KakaoError.sqlError("step (\(status)): \(msg)")
        }
    }

    struct Row {
        let stmt: OpaquePointer

        func int(_ col: Int32) -> Int {
            Int(sqlite3_column_int(stmt, col))
        }

        func int64(_ col: Int32) -> Int64 {
            sqlite3_column_int64(stmt, col)
        }

        func optionalInt64(_ col: Int32) -> Int64? {
            sqlite3_column_type(stmt, col) == SQLITE_NULL ? nil : int64(col)
        }

        func string(_ col: Int32) -> String? {
            guard let ptr = sqlite3_column_text(stmt, col) else { return nil }
            return String(cString: ptr)
        }

        func blob(_ col: Int32) -> Data? {
            guard sqlite3_column_type(stmt, col) == SQLITE_BLOB,
                  let ptr = sqlite3_column_blob(stmt, col) else { return nil }
            let count = Int(sqlite3_column_bytes(stmt, col))
            guard count > 0 else { return nil }
            return Data(bytes: ptr, count: count)
        }

        func bool(_ col: Int32) -> Bool {
            sqlite3_column_int(stmt, col) != 0
        }

        /// KakaoTalk stores timestamps as seconds since epoch.
        func kakaoDate(_ col: Int32) -> Date {
            let ts = sqlite3_column_int64(stmt, col)
            return Date(timeIntervalSince1970: Double(ts))
        }

        func optionalKakaoDate(_ col: Int32) -> Date? {
            let val = sqlite3_column_int64(stmt, col)
            return val == 0 ? nil : Date(timeIntervalSince1970: Double(val))
        }
    }
}

extension Chat.ChatType {
    /// Map KakaoTalk's integer chat type to our enum. Open chats are the rooms that carry a link.
    static func from(rawInt: Int, linkId: Int64 = 0) -> Self {
        if linkId != 0 { return .openChat }
        switch rawInt {
        case 0: return .direct
        case 1: return .group
        case 2: return .channel
        case 5: return .memo
        default: return .unknown
        }
    }
}
