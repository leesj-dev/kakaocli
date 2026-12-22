import Foundation

/// Pairs chat list rows with database chats by identity.
///
/// Row position is not a join key: chats inside a folder are missing from the list, pinned chats
/// move, and the list re-sorts whenever a message arrives. A wrong pair would store one chat's name
/// under another chat's ID, so anything that is not unique on both sides stays unpaired.
enum ChatRowPairing {
    struct Row {
        let name: String?
        /// Last message shown in the row, possibly truncated. Only read when the name is not enough.
        let preview: () -> String?
    }

    struct Candidate {
        /// Nil when the database does not know the name.
        let name: String?
        let lastMessage: String?
    }

    /// For each row, the index of its chat, or nil when it cannot be told for sure.
    static func pair(_ rows: [Row], with chats: [Candidate]) -> [Int?] {
        var result = [Int?](repeating: nil, count: rows.count)

        let rowsByName = Dictionary(grouping: rows.indices.filter { rows[$0].name != nil }) { normalize(rows[$0].name!) }
        let chatsByName = Dictionary(grouping: chats.indices.filter { chats[$0].name != nil }) { normalize(chats[$0].name!) }
        for (name, rowIndices) in rowsByName where rowIndices.count == 1 {
            if let match = chatsByName[name], match.count == 1 { result[rowIndices[0]] = match[0] }
        }

        // Chats without a name in the database are the ones harvest exists for. Match those on the
        // last message. Rows whose name belongs to a known chat are never considered here.
        let nameless = chats.indices.filter { chats[$0].name == nil }
        var claims: [Int: [Int]] = [:]
        for index in rows.indices where result[index] == nil {
            guard let name = rows[index].name, chatsByName[normalize(name)] == nil,
                  let preview = rows[index].preview().map(normalizePreview), preview.count >= 4 else { continue }
            let hits = nameless.filter { normalize(chats[$0].lastMessage ?? "").hasPrefix(preview) }
            if hits.count == 1 { claims[hits[0], default: []].append(index) }
        }
        for (chat, rowIndices) in claims where rowIndices.count == 1 {
            result[rowIndices[0]] = chat
        }
        return result
    }

    private static func normalize(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func normalizePreview(_ text: String) -> String {
        var preview = normalize(text)
        for ellipsis in ["…", "..."] where preview.hasSuffix(ellipsis) {
            preview.removeLast(ellipsis.count)
        }
        return preview
    }
}
