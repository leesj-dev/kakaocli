import CommonCrypto
import Foundation

/// Extracts device UUID and KakaoTalk user ID from the local system.
public enum DeviceInfo {

    /// Get the IOPlatformUUID from IORegistry.
    public static func platformUUID() throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/ioreg")
        process.arguments = ["-rd1", "-c", "IOPlatformExpertDevice"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        // Drain stdout before waitUntilExit() to avoid pipe-buffer deadlock on large ioreg output.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let output = String(data: data, encoding: .utf8) ?? ""
        // Parse: "IOPlatformUUID" = "XXXXXXXX-XXXX-XXXX-XXXX-XXXXXXXXXXXX"
        guard let range = output.range(of: #""IOPlatformUUID" = "([^"]+)""#, options: .regularExpression),
              let uuidRange = output[range].range(of: #"[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}"#, options: .regularExpression)
        else {
            throw KakaoError.uuidNotFound
        }
        return String(output[uuidRange])
    }

    /// Path to the KakaoTalk preferences plist.
    public static var preferencesPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Preferences/com.kakao.KakaoTalkMac.plist"
    }

    /// Path to the KakaoTalk container data directory.
    public static var containerPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/Library/Containers/com.kakao.KakaoTalkMac/Data/Library/Application Support/com.kakao.KakaoTalkMac"
    }

    /// Path to the container preferences plist (has more data than the global one).
    public static var containerPreferencesPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let prefDir = "\(home)/Library/Containers/com.kakao.KakaoTalkMac/Data/Library/Preferences"
        // Find the hex-suffixed plist: com.kakao.KakaoTalkMac.<HEX>.plist
        if let files = try? FileManager.default.contentsOfDirectory(atPath: prefDir) {
            for file in files where file.hasPrefix("com.kakao.KakaoTalkMac.") && file.hasSuffix(".plist") && file != "com.kakao.KakaoTalkMac.plist" {
                return "\(prefDir)/\(file)"
            }
        }
        return "\(prefDir)/com.kakao.KakaoTalkMac.plist"
    }

    /// Path to cached user ID file (`~/.kakaocli/user_id`).
    public static var cachedUserIdPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return "\(home)/.kakaocli/user_id"
    }

    /// Save a verified user ID to `~/.kakaocli/user_id` so subsequent commands skip auto-detection.
    /// Only call this once the ID has opened a database.
    public static func saveCachedUserId(_ id: Int) {
        let fm = FileManager.default
        let dir = (cachedUserIdPath as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? "\(id)\n".write(toFile: cachedUserIdPath, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cachedUserIdPath)
    }

    /// User ID forced through the `KAKAO_USER_ID` environment variable.
    public static func environmentUserId() -> Int? {
        positiveInt(ProcessInfo.processInfo.environment["KAKAO_USER_ID"])
    }

    /// User ID saved by a previous run. It may belong to an account that has since logged out.
    public static func cachedUserId() -> Int? {
        positiveInt(try? String(contentsOfFile: cachedUserIdPath, encoding: .utf8))
    }

    private static func positiveInt(_ raw: String?) -> Int? {
        guard let raw, let id = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)), id > 0 else { return nil }
        return id
    }

    /// The logged-in user's ID: environment override, then the cache, then detection.
    ///
    /// The cached ID is ignored when KakaoTalk's preferences name a different active account.
    /// Commands that open the database should use `DatabaseLocator`, which checks the ID against
    /// the database itself.
    public static func userId() throws -> Int {
        if let id = environmentUserId() { return id }
        if let cached = cachedUserId() {
            let active = activeAccountHashes()
            if active.isEmpty || active.contains(sha512Hex(String(cached))) { return cached }
        }
        return try detectUserId()
    }

    /// Detect the user ID from the KakaoTalk preferences plist, ignoring the environment and cache.
    ///
    /// Tries multiple strategies in order:
    /// 1. FSChatWindowTransparency common suffix (legacy)
    /// 2. Direct key lookup (userId, user_id, etc.)
    /// 3. Recover userId by reversing SHA-512 hash from plist revision keys (can take minutes)
    /// 4. FSChatWindowFrame_ common suffix
    public static func detectUserId() throws -> Int {
        let plistPaths = [containerPreferencesPath, preferencesPath]
        for plistPath in plistPaths {
            guard FileManager.default.fileExists(atPath: plistPath) else { continue }

            let url = URL(fileURLWithPath: plistPath)
            let data = try Data(contentsOf: url)
            guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                continue
            }

            // Strategy 1: Extract common suffix from FSChatWindowTransparency keys
            let transparencyPrefix = "FSChatWindowTransparency"
            let fsChatKeys = plist.keys.filter { $0.hasPrefix(transparencyPrefix) }
            if fsChatKeys.count >= 2 {
                let suffixes = fsChatKeys.map { String($0.dropFirst(transparencyPrefix.count)) }
                if let commonSuffix = longestCommonSuffix(suffixes), let id = Int(commonSuffix) {
                    return id
                }
            }

            // Strategy 2: Direct key lookup
            let candidateKeys = ["userId", "user_id", "KAKAO_USER_ID", "userID"]
            for key in candidateKeys {
                if let id = plist[key] as? Int { return id }
                if let str = plist[key] as? String, let id = Int(str) { return id }
            }

            // Strategy 3: Recover userId from SHA-512 hash in plist revision keys.
            // Newer KakaoTalk stores SHA-512(userId) as a suffix on keys like
            // "DESIGNATEDFRIENDSREVISION:<sha512hex>". The active account has non-zero values.
            for hash in activeAccountHashes(from: plist) {
                // Known candidates are instant to check; brute force is the last resort.
                if let match = candidateUserIds().first(where: { sha512Hex(String($0)) == hash }) {
                    return match
                }
                if let id = recoverUserIdFromSHA512(hexHash: hash) {
                    return id
                }
            }

            // Strategy 4: FSChatWindowFrame_ common suffix (newer KakaoTalk versions)
            let framePrefix = "NSWindow Frame FSChatWindowFrame_"
            let frameKeys = plist.keys.filter { $0.hasPrefix(framePrefix) }
            if frameKeys.count >= 2 {
                let suffixes = frameKeys.map { String($0.dropFirst(framePrefix.count)) }
                if let commonSuffix = longestCommonSuffix(suffixes), let id = Int(commonSuffix) {
                    return id
                }
            }
        }

        throw KakaoError.userIdNotFound(["Could not extract from FSChatWindowTransparency, revision key SHA-512, or FSChatWindowFrame_ keys"])
    }

    /// Read AlertKakaoIDsList from plist as candidate user IDs.
    public static func candidateUserIds() -> [Int] {
        let plistPaths = [containerPreferencesPath, preferencesPath]
        for plistPath in plistPaths {
            guard FileManager.default.fileExists(atPath: plistPath),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath)),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let ids = plist["AlertKakaoIDsList"] as? [Any] else { continue }

            return ids.compactMap { item -> Int? in
                if let id = item as? Int { return id > 0 ? id : nil }
                if let str = item as? String, let id = Int(str) { return id > 0 ? id : nil }
                return nil
            }
        }
        return []
    }

    /// All database files in the container, most recently written first.
    ///
    /// Every account that ever logged in on this Mac leaves its own file behind, and only the
    /// active account's file keeps being written.
    public static func discoverDatabaseFiles() -> [String] {
        discoverDatabaseFiles(in: containerPath)
    }

    static func discoverDatabaseFiles(in directory: String) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory) else { return [] }
        let written: (String) -> Date = { path in
            // In WAL mode the main file's mtime lags until the next checkpoint.
            [path, path + "-wal"].compactMap {
                (try? fm.attributesOfItem(atPath: $0))?[.modificationDate] as? Date
            }.max() ?? .distantPast
        }
        return entries
            .filter { $0.range(of: "^[0-9a-f]{78}(\\.db)?$", options: .regularExpression) != nil }
            .map { "\(directory)/\($0)" }
            .map { (path: $0, date: written($0)) }
            .sorted { ($0.date, $1.path) > ($1.date, $0.path) }
            .map(\.path)
    }

    /// The most recently written database file.
    public static func discoverDatabaseFile() -> String? {
        discoverDatabaseFiles().first
    }

    /// Count database files in the container (78-char hex files or .db files).
    public static func countDatabaseFiles() -> Int {
        discoverDatabaseFiles().count
    }

    /// SHA-512 hashes of the accounts KakaoTalk's preferences mark as active, sorted.
    /// Keys like `DESIGNATEDFRIENDSREVISION:<sha512hex>` appear with non-zero values for them.
    /// A Mac that has seen several accounts can list more than one.
    public static func activeAccountHashes() -> [String] {
        for plistPath in [containerPreferencesPath, preferencesPath] {
            guard let data = FileManager.default.contents(atPath: plistPath),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { continue }
            let hashes = activeAccountHashes(from: plist)
            if !hashes.isEmpty { return hashes }
        }
        return []
    }

    public static func activeAccountHash() -> String? {
        activeAccountHashes().first
    }

    static func activeAccountHashes(from plist: [String: Any]) -> [String] {
        // SHA-512("0") is the default/empty account.
        let emptyHash = sha512Hex("0")
        let prefix = "DESIGNATEDFRIENDSREVISION:"
        return plist.compactMap { key, value -> String? in
            guard key.hasPrefix(prefix), let revision = value as? NSNumber, revision.doubleValue != 0 else { return nil }
            let hash = String(key.dropFirst(prefix.count))
            return hash == emptyHash ? nil : hash
        }.sorted()
    }

    /// Hex-encoded SHA-512 of a string.
    static func sha512Hex(_ string: String) -> String {
        let bytes = Array(string.utf8)
        var hash = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
        CC_SHA512(bytes, CC_LONG(bytes.count), &hash)
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// Recover a userId by brute-forcing the SHA-512 pre-image.
    ///
    /// The search is split across all cores; IDs in the hundreds of millions take tens of seconds.
    /// Callers should cache the result. Returns nil when the budget runs out.
    public static func recoverUserIdFromSHA512(
        hexHash: String, timeout: TimeInterval = 180, maxId: Int = 1_000_000_000
    ) -> Int? {
        guard hexHash.count == 128 else { return nil }
        let hexChars = Array(hexHash)
        var parsed = [UInt8](repeating: 0, count: 64)
        for i in 0..<64 {
            guard let byte = UInt8(String(hexChars[i * 2...i * 2 + 1]), radix: 16) else { return nil }
            parsed[i] = byte
        }

        let target = parsed
        let start = Date()
        let workers = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let state = SearchState()

        // Each worker strides by `workers`, so together they cover 0..<maxId.
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            var hash = [UInt8](repeating: 0, count: Int(CC_SHA512_DIGEST_LENGTH))
            var sinceCheck = 0
            for id in stride(from: worker, to: maxId, by: workers) {
                sinceCheck += 1
                if sinceCheck == 200_000 {
                    sinceCheck = 0
                    let elapsed = Date().timeIntervalSince(start)
                    if state.isDone || elapsed > timeout { return }
                    if worker == 0 { state.reportProgress(checked: id, elapsed: elapsed) }
                }
                let bytes = Array(String(id).utf8)
                CC_SHA512(bytes, CC_LONG(bytes.count), &hash)
                if hash == target {
                    state.found(id)
                    return
                }
            }
        }
        return state.result
    }

    private final class SearchState: @unchecked Sendable {
        private let lock = NSLock()
        private var id: Int?
        private var lastReport: TimeInterval = 0

        var result: Int? { lock.withLock { id } }
        var isDone: Bool { result != nil }
        func found(_ id: Int) { lock.withLock { self.id = id } }
        func reportProgress(checked: Int, elapsed: TimeInterval) {
            guard elapsed - lastReport >= 5 else { return }
            lastReport = elapsed
            fputs("Recovering user ID: \(checked / 1_000_000)M checked (\(Int(elapsed))s)\n", stderr)
        }
    }

    private static func longestCommonSuffix(_ strings: [String]) -> String? {
        guard let first = strings.first else { return nil }
        let reversed = strings.map { String($0.reversed()) }
        var commonLen = 0
        for i in reversed[0].indices {
            let ch = reversed[0][i]
            if reversed.allSatisfy({ i < $0.endIndex && $0[i] == ch }) {
                commonLen += 1
            } else {
                break
            }
        }
        guard commonLen > 0 else { return nil }
        return String(first.suffix(commonLen))
    }
}

public enum KakaoError: Error, CustomStringConvertible {
    case uuidNotFound
    case plistNotFound(String)
    case plistParseError
    case userIdNotFound([String])
    case databaseNotFound(String)
    case databaseOpenFailed(String)
    case sqlError(String)
    case kakaoTalkNotInstalled
    case accountChanged

    public var description: String {
        switch self {
        case .uuidNotFound:
            return "Could not read IOPlatformUUID from ioreg"
        case .plistNotFound(let path):
            return "KakaoTalk preferences not found at \(path). Is KakaoTalk installed?"
        case .plistParseError:
            return "Failed to parse KakaoTalk preferences plist"
        case .userIdNotFound(let keys):
            return "Could not find user ID in plist. Available keys: \(keys.joined(separator: ", "))"
        case .databaseNotFound(let path):
            return "KakaoTalk database not found at \(path)"
        case .databaseOpenFailed(let msg):
            return "Failed to open database: \(msg)"
        case .sqlError(let msg):
            return "SQL error: \(msg)"
        case .kakaoTalkNotInstalled:
            return "KakaoTalk.app is not installed"
        case .accountChanged:
            return "KakaoTalk switched to a different account; restart to follow the new one"
        }
    }
}
