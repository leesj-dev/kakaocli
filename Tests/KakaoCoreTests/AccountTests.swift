import Foundation
import Testing
@testable import KakaoCore

/// `opens` maps a database path to the user ID whose key opens it.
private func locator(
    files: [String], opens: [String: Int], explicit: Int? = nil, cached: Int? = nil, listed: [Int] = [],
    detect: @escaping () -> Int? = { nil }
) -> DatabaseLocator {
    DatabaseLocator(
        files: { files }, explicitUserId: explicit, cachedUserId: cached, listedUserIds: { listed },
        detectUserId: detect, deriveKey: { "key-\($0)" },
        open: { path, key in opens[path].map { "key-\($0)" } == key ? DatabaseReader(databasePath: path) : nil }
    )
}

@Test func locatorUsesTheCachedUserWithoutDetecting() throws {
    var detected = false
    let hit = try locator(files: ["a"], opens: ["a": 1], cached: 1, detect: { detected = true; return nil }).locate()
    #expect(hit.userId == 1 && hit.isMostRecent && !detected)
}

@Test func locatorPrefersTheActiveAccountOverAStaleCache() throws {
    let files = ["new", "old"], opens = ["new": 2, "old": 1]
    #expect(try locator(files: files, opens: opens, cached: 1, listed: [2]).locate().path == "new")
    #expect(try locator(files: files, opens: opens, cached: 1, detect: { 2 }).locate().path == "new")

    let fallback = try locator(files: files, opens: opens, cached: 1).locate()
    #expect(fallback.path == "old" && !fallback.isMostRecent)
}

@Test func locatorHonorsAnExplicitUserOrFails() throws {
    let files = ["new", "old"], opens = ["new": 2, "old": 1]
    #expect(try locator(files: files, opens: opens, explicit: 1, cached: 2).locate().path == "old")
    #expect(throws: KakaoError.self) { try locator(files: files, opens: opens, explicit: 3, cached: 2).locate() }
    #expect(throws: KakaoError.self) { try locator(files: [], opens: [:], cached: 2).locate() }
}

@Test func databaseFilesAreOrderedByLastWrite() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kakaocli-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func touch(_ name: String, _ seconds: TimeInterval) throws {
        let path = dir.appendingPathComponent(name).path
        FileManager.default.createFile(atPath: path, contents: nil)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: path)
    }
    let a = String(repeating: "a", count: 78), b = String(repeating: "b", count: 78)
    try touch(a, 100)
    try touch(b, 50)
    try touch(b + "-wal", 200)
    try touch("notes.txt", 300)
    #expect(DeviceInfo.discoverDatabaseFiles(in: dir.path).map { ($0 as NSString).lastPathComponent } == [b, a])
}

@Test func activeAccountHashesSkipEmptyAndInactiveAccounts() {
    let active = DeviceInfo.sha512Hex("123"), inactive = DeviceInfo.sha512Hex("456")
    let prefix = "DESIGNATEDFRIENDSREVISION:"
    #expect(DeviceInfo.activeAccountHashes(from: [
        prefix + active: 7, prefix + inactive: 0, prefix + DeviceInfo.sha512Hex("0"): 3, "other": 1,
    ]) == [active])
}

@Test func userIdIsRecoveredFromItsHash() {
    #expect(DeviceInfo.recoverUserIdFromSHA512(hexHash: DeviceInfo.sha512Hex("39651"), maxId: 50_000) == 39651)
    #expect(DeviceInfo.recoverUserIdFromSHA512(hexHash: DeviceInfo.sha512Hex("999999"), maxId: 1000) == nil)
    #expect(DeviceInfo.recoverUserIdFromSHA512(hexHash: "deadbeef") == nil)
}
