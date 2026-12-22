import Testing
@testable import KakaoCore

private func row(_ name: String?, _ preview: String? = nil) -> ChatRowPairing.Row { .init(name: name, preview: { preview }) }
private func chat(_ name: String?, last: String? = nil) -> ChatRowPairing.Candidate { .init(name: name, lastMessage: last) }

@Test func rowsPairByNameNotPosition() {
    // "숨김" sits in a folder, so every row after it is shifted.
    let chats = [chat("숨김"), chat("가족"), chat("회사")]
    #expect(ChatRowPairing.pair([row("회사"), row("가족")], with: chats) == [2, 1])
}

@Test func ambiguousNamesStayUnpaired() {
    #expect(ChatRowPairing.pair([row("민수")], with: [chat("민수"), chat("민수")]) == [nil])
    #expect(ChatRowPairing.pair([row("민수"), row("민수")], with: [chat("민수")]) == [nil, nil])
    #expect(ChatRowPairing.pair([row(nil)], with: [chat("민수")]) == [nil])
}

@Test func namelessChatsPairByUniquePreview() {
    let chats = [chat(nil, last: "내일 회의는\n10시에 시작합니다"), chat(nil, last: "네"), chat("가족")]
    #expect(ChatRowPairing.pair([row("동아리", "내일 회의는 10시에…")], with: chats) == [0])
    // Too short, no match, or claimed by two rows.
    #expect(ChatRowPairing.pair([row("동아리", "네")], with: chats) == [nil])
    #expect(ChatRowPairing.pair([row("동아리", "다른 내용입니다")], with: chats) == [nil])
    #expect(ChatRowPairing.pair([row("A", "내일 회의는"), row("B", "내일 회의는")], with: chats) == [nil, nil])
}
