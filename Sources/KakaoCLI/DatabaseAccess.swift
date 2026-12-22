import Foundation
import KakaoCore

/// Open the database given on the command line, or locate the active account's.
func openDatabase(dbPath: String?, key: String?) throws -> DatabaseReader {
    if let path = try dbPath ?? (key == nil ? nil : newestDatabase()) {
        let reader = DatabaseReader(databasePath: path)
        try reader.open(key: key)
        return reader
    }

    let location = try DatabaseLocator.system(uuid: DeviceInfo.platformUUID()).locate()
    if let userId = location.userId, location.isMostRecent, userId != DeviceInfo.cachedUserId() {
        DeviceInfo.saveCachedUserId(userId)
    }
    if !location.isMostRecent {
        fputs("""
            Warning: the most recently used KakaoTalk database could not be opened, so an older one is \
            being read. If you switched accounts, run: kakaocli auth --user-id <ID>\n
            """, stderr)
    }
    return location.reader
}

/// Resolve database path and key for callers that open the database themselves.
func resolveDatabasePath(dbPath: String?, key: String?) throws -> (path: String, key: String?) {
    if let path = try dbPath ?? (key == nil ? nil : newestDatabase()) {
        return (path, key)
    }
    let reader = try openDatabase(dbPath: nil, key: nil)
    defer { reader.close() }
    return (reader.databasePath, reader.openedKey)
}

private func newestDatabase() throws -> String {
    guard let path = DeviceInfo.discoverDatabaseFile() else {
        throw KakaoError.databaseNotFound(DeviceInfo.containerPath)
    }
    return path
}
