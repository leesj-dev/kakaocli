import Foundation
import Testing
@testable import KakaoCore

@Test func testMetadataStoreISO8601RoundTrip() throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("kakaocli-meta-test-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }

    let store = MetadataStore(path: url.path)
    store.update(chatId: 42, name: "테스트 방", memberCount: 3, chatType: 1, messageCount: 100)
    try store.save()

    let reloaded = MetadataStore(path: url.path)
    #expect(reloaded.count == 1)
    #expect(reloaded.name(for: 42) == "테스트 방")
    #expect(reloaded.info(for: 42)?.memberCount == 3)
    #expect(reloaded.info(for: 42)?.lastHarvested != nil)
}

@Test func testMetadataStorePreservesCorruptFileOnSave() throws {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("kakaocli-meta-corrupt-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }

    let original = Data("{not valid json".utf8)
    try original.write(to: url)

    let store = MetadataStore(path: url.path)
    #expect(store.count == 0)
    store.update(chatId: 1, name: "Should Not Overwrite")
    #expect(throws: (any Error).self) {
        try store.save()
    }
    let after = try Data(contentsOf: url)
    #expect(after == original)
}
