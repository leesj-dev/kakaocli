import Testing
@testable import KakaoCore

private typealias C = ChatNameMatcher.Candidate

private let sampleChats = [
    C(name: "주의 평강을 시연하다.", isGroup: true),
    C(name: "홍길동, 김철수, 이영희", isGroup: true),
    C(name: "홍길동", isGroup: false),
    C(name: "프로젝트(홍길동)", isGroup: true),
]

@Test func testPersonNamePrefersSingleDirectChat() {
    #expect(ChatNameMatcher.pick("홍길동", from: sampleChats) == .found(2))
}

@Test func testExactNameWins() {
    #expect(ChatNameMatcher.pick("프로젝트(홍길동)", from: sampleChats) == .found(3))
}

@Test func testSingleSubstringMatch() {
    #expect(ChatNameMatcher.pick("평강", from: sampleChats) == .found(0))
}

@Test func testNotFound() {
    #expect(ChatNameMatcher.pick("없는사람", from: sampleChats) == .notFound)
}

@Test func testMultipleGroupMatchesAreAmbiguous() {
    let groups = [C(name: "민수 가족방", isGroup: true), C(name: "민수 회사", isGroup: true)]
    #expect(ChatNameMatcher.pick("민수", from: groups) == .ambiguous(["민수 가족방", "민수 회사"]))
}

@Test func testMultipleDirectMatchesAreAmbiguous() {
    let directs = [C(name: "김민수", isGroup: false), C(name: "이민수", isGroup: false)]
    #expect(ChatNameMatcher.pick("민수", from: directs) == .ambiguous(["김민수", "이민수"]))
}
