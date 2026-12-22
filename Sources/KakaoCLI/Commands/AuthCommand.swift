import ArgumentParser
import Foundation
import KakaoCore

struct AuthCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth",
        abstract: "Derive keys and verify database access"
    )

    @Flag(name: .long, help: "Show derived values (key, db name) for debugging")
    var verbose = false

    @Option(name: .long, help: "Override user ID instead of reading from plist")
    var userId: Int?

    @Option(name: .long, help: "Override device UUID instead of reading from ioreg")
    var uuid: String?

    @Flag(name: .long, help: "Ignore the cached user ID and detect it again")
    var refresh = false

    func run() throws {
        let deviceUUID = try uuid ?? DeviceInfo.platformUUID()
        print("UUID: \(deviceUUID)")

        // Every account that has used this Mac leaves its own file; the newest is the active one.
        let files = DeviceInfo.discoverDatabaseFiles()
        guard !files.isEmpty else {
            print("\nNo database file found in: \(DeviceInfo.containerPath)")
            print("Open KakaoTalk once, and check that your terminal has Full Disk Access.")
            throw ExitCode.failure
        }
        for file in files {
            print("Discovered DB: \((file as NSString).lastPathComponent)")
        }

        let location: DatabaseLocator.Location
        do {
            location = try DatabaseLocator.system(uuid: deviceUUID, userId: userId, refresh: refresh).locate()
        } catch {
            print("\nCould not open the database: \(error)")
            print("To find your user ID, check your KakaoTalk mobile app settings")
            print("or search your plist: defaults read com.kakao.KakaoTalkMac")
            throw ExitCode.failure
        }
        defer { location.reader.close() }

        if let userId = location.userId {
            print("User ID: \(userId)")
            if verbose {
                print("Database name: \(KeyDerivation.databaseName(userId: userId, uuid: deviceUUID))")
                print("Secure key: \((location.key ?? "").prefix(16))...")
            }
        }
        print("Database: \(location.path)")

        let tables = try location.reader.schema()
        print("\nDatabase opened successfully!")
        print("Tables found: \(tables.count)")
        for table in tables {
            print("  - \(table.name)")
        }

        guard location.isMostRecent else {
            print("\nWarning: this is not the most recently used database, which could not be opened.")
            print("If you switched accounts, run: kakaocli auth --user-id <YOUR_KAKAO_USER_ID>")
            throw ExitCode.failure
        }
        if let userId = location.userId, uuid == nil {
            DeviceInfo.saveCachedUserId(userId)
        }
    }
}
