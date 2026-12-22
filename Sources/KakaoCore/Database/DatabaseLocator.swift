import Foundation

/// Finds the active account's database and a key that actually opens it.
///
/// A file existing under a derived name is not proof of anything: when several accounts have used
/// this Mac, a cached user ID can still open the previous account's leftover database. So the most
/// recently written file is always tried first, and older files are only a fallback.
public struct DatabaseLocator {
    public struct Location {
        public let path: String
        public let key: String?
        public let userId: Int?
        /// Already open; the caller owns it.
        public let reader: DatabaseReader
        /// False when the most recently written database could not be opened.
        public let isMostRecent: Bool
    }

    /// Database paths, most recently written first.
    var files: () -> [String]
    var explicitUserId: Int?
    var cachedUserId: Int?
    var listedUserIds: () -> [Int]
    /// Slow; only called when no known ID opens the most recent database.
    var detectUserId: () -> Int?
    var deriveKey: (Int) -> String
    var open: (_ path: String, _ key: String) -> DatabaseReader?

    /// Locate using this Mac's KakaoTalk container and preferences.
    /// - Parameter refresh: Ignore the cached user ID and detect it again.
    public static func system(uuid: String, userId: Int? = nil, refresh: Bool = false) -> DatabaseLocator {
        DatabaseLocator(
            files: { DeviceInfo.discoverDatabaseFiles() },
            explicitUserId: userId ?? DeviceInfo.environmentUserId(),
            cachedUserId: refresh ? nil : DeviceInfo.cachedUserId(),
            listedUserIds: { DeviceInfo.candidateUserIds() },
            detectUserId: { try? DeviceInfo.detectUserId() },
            deriveKey: { KeyDerivation.secureKey(userId: $0, uuid: uuid) },
            open: { path, key in
                let reader = DatabaseReader(databasePath: path)
                return reader.tryOpen(key: key) ? reader : nil
            }
        )
    }

    public func locate() throws -> Location {
        let paths = files()
        guard !paths.isEmpty else { throw KakaoError.databaseNotFound(DeviceInfo.containerPath) }

        func attempt(_ path: String, _ ids: [Int]) -> Location? {
            for id in ids {
                let key = deriveKey(id)
                if let reader = open(path, key) {
                    return Location(path: path, key: key, userId: id, reader: reader, isMostRecent: path == paths[0])
                }
            }
            return nil
        }

        if let explicitUserId {
            for path in paths {
                if let hit = attempt(path, [explicitUserId]) { return hit }
            }
            throw KakaoError.databaseOpenFailed("user ID \(explicitUserId) does not open any KakaoTalk database on this Mac")
        }

        var known = cachedUserId.map { [$0] } ?? []
        known += listedUserIds().filter { !known.contains($0) }

        if let hit = attempt(paths[0], known) { return hit }
        if let detected = detectUserId(), !known.contains(detected) {
            known.append(detected)
            if let hit = attempt(paths[0], [detected]) { return hit }
        }
        for path in paths.dropFirst() {
            if let hit = attempt(path, known) { return hit }
        }
        throw KakaoError.databaseOpenFailed(
            "no known user ID opens the KakaoTalk database. Provide it with: kakaocli auth --user-id <ID>"
        )
    }
}
