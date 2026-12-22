import Foundation

/// A KakaoTalk chat room.
public struct Chat: Sendable {
    public let id: Int64
    public let type: ChatType
    /// `NTChatRoom.type` as stored by KakaoTalk.
    public let rawType: Int
    public let displayName: String
    public let memberCount: Int
    public let lastMessageId: Int64?
    public let lastMessageAt: Date?
    public let unreadCount: Int

    public func renamed(_ name: String) -> Chat {
        Chat(id: id, type: type, rawType: rawType, displayName: name, memberCount: memberCount, lastMessageId: lastMessageId,
             lastMessageAt: lastMessageAt, unreadCount: unreadCount)
    }

    /// Placeholder used when neither the database nor harvested metadata knows the name.
    public static let unknownName = "(unknown)"

    public enum ChatType: String, Sendable {
        case direct = "direct"
        case group = "group"
        case openChat = "open"
        case channel = "channel"
        /// The chat with yourself (나와의 채팅).
        case memo = "memo"
        case unknown = "unknown"
    }
}
