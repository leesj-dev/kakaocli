import ArgumentParser
import Foundation
import KakaoCore

struct SyncCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sync",
        abstract: "Watch for new messages and output as JSON (for AI agents)"
    )

    @Flag(name: .long, help: "Continuously watch for new messages (NDJSON output)")
    var follow = false

    @Option(name: .long, help: "POST new messages to this webhook URL")
    var webhook: String?

    @Option(name: .long, help: "Poll interval in seconds (default: 2)")
    var interval: Double = 2.0

    @Option(name: .long, help: "Emit messages after this logId (default: only new ones). Without --follow, print them and exit")
    var sinceLogId: Int64?

    @Option(name: .long, help: "Seconds between re-reads of recent messages that catch late or changed ones (default: 60)")
    var rescanInterval: Double = 60

    @Option(name: .long, help: "How many hours back each re-read reaches (default: 168)")
    var rescanHours: Double = 168

    @Option(name: .long, help: "Path to database file")
    var db: String?

    @Option(name: .long, help: "Database encryption key")
    var key: String?

    func validate() throws {
        guard interval > 0, rescanInterval > 0, rescanHours >= 0 else {
            throw ValidationError("--interval and --rescan-interval must be positive, --rescan-hours must not be negative")
        }
        if let sinceLogId, sinceLogId < 0 { throw ValidationError("--since-log-id must not be negative") }
        if let webhook, webhookURL == nil { throw ValidationError("Invalid webhook URL: \(webhook)") }
    }

    private var webhookURL: URL? {
        guard let webhook, let url = URL(string: webhook), url.host != nil,
              ["http", "https"].contains(url.scheme?.lowercased()) else { return nil }
        return url
    }

    func run() throws {
        let accounts = DeviceInfo.activeAccountHashes()
        let (path, secureKey) = try resolveDatabasePath(dbPath: db, key: key)

        if !follow && webhook == nil && sinceLogId == nil {
            // One-shot: show current high-water mark
            let reader = DatabaseReader(databasePath: path)
            try reader.open(key: secureKey)
            defer { reader.close() }
            let maxId = try reader.maxLogId()
            print("{\"status\":\"ready\",\"max_log_id\":\(maxId)}")
            return
        }

        let usesDefaultDatabase = db == nil
        let watcher = DatabaseWatcher(
            databasePath: path,
            key: secureKey,
            startFromLogId: sinceLogId,
            options: .init(
                pollInterval: interval,
                rescanInterval: rescanInterval,
                rescanWindow: rescanHours * 3600
            ),
            verifySource: {
                let current = DeviceInfo.activeAccountHashes()
                if usesDefaultDatabase, !accounts.isEmpty, !current.isEmpty, current != accounts {
                    throw KakaoError.accountChanged
                }
            }
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let printMessages: ([SyncMessage]) -> Void = { messages in
            for message in messages {
                // NDJSON: one JSON object per line
                if let data = try? encoder.encode(message), let line = String(data: data, encoding: .utf8) {
                    print(line)
                }
            }
            fflush(stdout)
        }

        if !follow && webhook == nil {
            try watcher.catchUp(onMessages: printMessages)
            return
        }

        let queue = webhookURL.map { url in
            let publisher = WebhookPublisher(url: url)
            fputs("Webhook: \(url.absoluteString)\n", stderr)
            return WebhookQueue(log: { fputs("\($0)\n", stderr) }, publish: publisher.publish)
        }

        // Handle Ctrl-C gracefully
        signal(SIGINT) { _ in
            fputs("\nStopping sync...\n", stderr)
            Darwin.exit(0)
        }

        fputs("Watching for new messages (poll every \(interval)s)...\n", stderr)

        // Exits non-zero when polling keeps failing, so a supervisor can restart it.
        try watcher.watch(
            onMessages: { messages in
                printMessages(messages)
                queue?.enqueue(messages)
            },
            onError: { error in
                fputs("Error: \(error)\n", stderr)
            },
            onPoll: { queue?.flush() }
        )
    }
}
