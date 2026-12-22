import AppKit
import ApplicationServices
import Foundation
import Vision

/// Harvests KakaoTalk chat history by opening chats, scrolling to load messages,
/// and clicking "View Previous Chats" to fetch older history.
/// Also captures display names from the UI that may be missing from the database.
public enum ChatHarvester {

    public struct HarvestResult {
        public let chatId: Int64
        public let uiName: String
        public let messagesBefore: Int
        public let messagesAfter: Int
        public let skipped: Bool
        public let skipReason: String?
    }

    public struct Options {
        public var maxChats: Int
        public var maxScrollsPerChat: Int
        public var maxPreviousClicks: Int
        public var namesOnly: Bool
        public var skipUnread: Bool
        public var scrollDelay: TimeInterval

        public init(
            maxChats: Int = 0,
            maxScrollsPerChat: Int = 15,
            maxPreviousClicks: Int = 10,
            namesOnly: Bool = false,
            skipUnread: Bool = true,
            scrollDelay: TimeInterval = 1.5
        ) {
            self.maxChats = maxChats
            self.maxScrollsPerChat = maxScrollsPerChat
            self.maxPreviousClicks = maxPreviousClicks
            self.namesOnly = namesOnly
            self.skipUnread = skipUnread
            self.scrollDelay = scrollDelay
        }
    }

    /// Harvest chat history and names by automating the KakaoTalk UI.
    ///
    /// For each chat: opens it, reads the UI name, scrolls up and clicks
    /// "View Previous Chats" to load older messages, then saves metadata.
    /// Skips chats with unread messages.
    public static func harvest(
        db: DatabaseReader,
        metadata: MetadataStore,
        options: Options,
        progress: @escaping (String) -> Void
    ) throws -> [HarvestResult] {
        // Stop before any UI work when the results could not be saved anyway.
        if let error = metadata.loadError { throw error }

        // 1. Get the database chats, newest first
        let dbChats = try db.chats(limit: Int(Int32.max))
        let counts = try messageCounts(db: db)
        progress("Found \(dbChats.count) chats in database")

        // 2. Bring up KakaoTalk with only its main window open
        let ui = KakaoSendUI()
        let opener = ChatOpener(ui: ui)
        try ui.prepare()
        let mainWindow = try opener.isolateMainWindow()

        // 3. Read the chat list
        guard AXHelpers.selectChatsTab(mainWindow), let table = AXHelpers.chatListTable(mainWindow) else {
            throw AutomationError.chatNotFound("chat list table")
        }
        let rows = AXHelpers.chatRows(table)
        progress("Found \(rows.count) chats in UI")

        // 4. Pair rows with database chats
        let candidates = try dbChats.map { chat in
            chat.displayName == Chat.unknownName
                ? ChatRowPairing.Candidate(name: nil, lastMessage: try lastMessage(db: db, chatId: chat.id))
                : ChatRowPairing.Candidate(name: chat.displayName, lastMessage: nil)
        }
        let uiRows = rows.map { row in
            ChatRowPairing.Row(name: AXHelpers.chatRowName(row), preview: { AXHelpers.chatRowPreview(row) })
        }
        let chatForRow = ChatRowPairing.pair(uiRows, with: candidates)
        let pairs = rows.indices.compactMap { index in
            chatForRow[index].map { (row: rows[index], name: uiRows[index].name!, chat: dbChats[$0]) }
        }
        if pairs.count < rows.count {
            progress("Skipping \(rows.count - pairs.count) rows that match no single database chat")
        }

        let limit = options.maxChats > 0 ? min(options.maxChats, pairs.count) : pairs.count
        var results: [HarvestResult] = []

        // 5. Process each chat
        for (index, pair) in pairs.prefix(limit).enumerated() {
            let (row, uiName, chat) = pair
            let label = "[\(index + 1)/\(limit)]"
            let messagesBefore = counts[chat.id] ?? 0

            func record(after: Int, skipped: String? = nil) {
                metadata.update(chatId: chat.id, name: uiName, memberCount: chat.memberCount,
                                chatType: chat.rawType, messageCount: after)
                results.append(HarvestResult(
                    chatId: chat.id, uiName: uiName,
                    messagesBefore: messagesBefore, messagesAfter: after,
                    skipped: skipped != nil, skipReason: skipped
                ))
            }

            if options.namesOnly {
                record(after: messagesBefore)
                continue
            }
            // Opening a chat marks it as read, so use the count as of now, not as of the start.
            let unread = try unreadCount(db: db, chatId: chat.id)
            if options.skipUnread && unread > 0 {
                progress("\(label) Skipping \(uiName) (\(unread) unread)")
                record(after: messagesBefore, skipped: "\(unread) unread")
                continue
            }

            progress("\(label) \(uiName) (\(messagesBefore) msgs)...")
            let chatWindow: AXUIElement
            do {
                chatWindow = try opener.open(row, title: uiName, main: mainWindow)
            } catch {
                progress("  Warning: \(error)")
                record(after: messagesBefore, skipped: "window didn't open")
                // Whatever did open must not be mistaken for the next chat.
                _ = try opener.isolateMainWindow()
                continue
            }

            // Load older messages: scroll to top, then click "View Previous Chats" repeatedly
            let messagesAfter = loadHistory(
                app: try AXHelpers.appElement(bundleId: KakaoAutomator.bundleId),
                chatWindow: chatWindow,
                db: db, chatId: chat.id,
                windowTitle: AXHelpers.title(chatWindow) ?? uiName,
                initialCount: messagesBefore,
                options: options,
                progress: progress
            )
            _ = AXHelpers.closeWindow(chatWindow)
            Thread.sleep(forTimeInterval: 0.5)

            let loaded = messagesAfter - messagesBefore
            progress(loaded > 0 ? "  +\(loaded) messages (total: \(messagesAfter))" : "  No new messages to load")
            record(after: messagesAfter)
        }

        return results
    }

    // MARK: - Private Helpers

    private static func messageCounts(db: DatabaseReader) throws -> [Int64: Int] {
        try db.rawQuery("SELECT chatId, COUNT(*) FROM NTChatMessage GROUP BY chatId").reduce(into: [:]) { counts, row in
            if let id = row[0] as? Int64, let count = row[1] as? Int64 { counts[id] = Int(count) }
        }
    }

    private static func unreadCount(db: DatabaseReader, chatId: Int64) throws -> Int64 {
        try db.rawQuery("SELECT countOfNewMessage FROM NTChatRoom WHERE chatId = \(chatId)").first?[0] as? Int64 ?? 0
    }

    private static func lastMessage(db: DatabaseReader, chatId: Int64) throws -> String? {
        try db.rawQuery("""
            SELECT message FROM NTChatMessage
            WHERE chatId = \(chatId) AND logId < \(Int64.max) ORDER BY logId DESC LIMIT 1
            """).first?[0] as? String
    }

    /// Main history loading loop for a single chat.
    /// Scrolls to top, then uses OCR to find "View Previous Chats" and click it.
    private static func loadHistory(
        app: AXUIElement,
        chatWindow: AXUIElement,
        db: DatabaseReader,
        chatId: Int64,
        windowTitle: String,
        initialCount: Int,
        options: Options,
        progress: @escaping (String) -> Void
    ) -> Int {
        guard let winPos = AXHelpers.position(chatWindow),
              let winSize = AXHelpers.size(chatWindow) else {
            return initialCount
        }

        var currentCount = initialCount
        let scrollX = Int(winPos.x + winSize.width / 2)
        let scrollY = Int(winPos.y + winSize.height / 2)

        // Phase 1: Activate KakaoTalk and raise the chat window BEFORE scrolling.
        // This avoids scroll-position reset that can happen when peekaboo click --app
        // activates the app (focus change can cause the chat to jump to the bottom).
        activateAndRaise(chatWindow)

        // Phase 2: Scroll to top with KakaoTalk in the foreground.
        scrollToTop(scrollX: scrollX, scrollY: scrollY, progress: progress)

        // The screenshot shows private messages: keep it out of shared /tmp and delete it afterwards.
        let screenshotPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("kakaocli_harvest_\(chatId).png").path
        defer { try? FileManager.default.removeItem(atPath: screenshotPath) }

        // Phase 3: Repeatedly find + click "View Previous Chats" via OCR
        for attempt in 0..<options.maxPreviousClicks {
            // Take screenshot and OCR to find "View Previous Chats"
            guard let buttonCenter = findViewPreviousChatsViaOCR(
                windowTitle: windowTitle,
                windowPos: winPos,
                windowSize: winSize,
                screenshotPath: screenshotPath
            ) else {
                progress("  No 'View Previous Chats' found in screenshot")
                break
            }

            let clickX = Int(buttonCenter.x)
            let clickY = Int(buttonCenter.y)

            // Click using direct CGEvent (KakaoTalk is already frontmost from activate above)
            progress("  Clicking 'View Previous Chats' at (\(clickX),\(clickY)) (attempt \(attempt + 1))...")
            clickAtScreenPoint(CGPoint(x: Double(clickX), y: Double(clickY)))
            Thread.sleep(forTimeInterval: 2.5)

            // Check if paywall dialog appeared (new popup window)
            if dismissPaywallIfPresent(app: app, chatWindowTitle: windowTitle) {
                progress("  Hit Talk Drive Plus paywall, dismissed")
                break
            }

            // Wait for messages to load into DB
            Thread.sleep(forTimeInterval: options.scrollDelay)

            // Check message count
            let newCount = queryMessageCount(db: db, chatId: chatId)
            if newCount > currentCount {
                let delta = newCount - initialCount
                progress("  +\(delta) messages loaded so far")
                currentCount = newCount
                // Re-activate and scroll to top for next "View Previous Chats"
                activateAndRaise(chatWindow)
                scrollToTop(scrollX: scrollX, scrollY: scrollY, progress: progress)
            } else {
                // No new messages — might have hit the limit silently
                break
            }
        }

        return currentCount
    }

    /// Activate KakaoTalk and raise a specific window to the front.
    /// This ensures CGEvent clicks reach the correct window.
    private static func activateAndRaise(_ window: AXUIElement) {
        try? AXHelpers.activateApp(bundleId: KakaoAutomator.bundleId)
        _ = AXHelpers.performAction(window, kAXRaiseAction as String)
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// Click at a screen point using CGEvent (goes to frontmost window at those coordinates).
    private static func clickAtScreenPoint(_ point: CGPoint) {
        if let mouseDown = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                    mouseCursorPosition: point, mouseButton: .left),
           let mouseUp = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
                                  mouseCursorPosition: point, mouseButton: .left) {
            mouseDown.post(tap: .cghidEventTap)
            usleep(50_000)
            mouseUp.post(tap: .cghidEventTap)
        }
    }

    /// Scroll to the top of the chat's message area.
    /// Positions cursor over the chat window and scrolls without focus change,
    /// relying on macOS sending scroll events to the window under the cursor.
    private static func scrollToTop(scrollX: Int, scrollY: Int, progress: @escaping (String) -> Void) {
        progress("  Scrolling to top...")
        shellExec("cliclick", "m:\(scrollX),\(scrollY)")
        Thread.sleep(forTimeInterval: 0.2)
        for _ in 0..<15 {
            shellExec("peekaboo", "scroll", "--direction", "up",
                      "--amount", "100", "--no-auto-focus")
            Thread.sleep(forTimeInterval: 0.15)
        }
        Thread.sleep(forTimeInterval: 0.5)
    }

    // MARK: - Vision OCR

    /// Get the CGWindow ID for a KakaoTalk window by title.
    private static func getWindowId(title: String) -> Int? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["peekaboo", "window", "list", "--app", "KakaoTalk", "-j"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch { return nil }

        // Drain the pipe before waiting, or a large listing deadlocks both processes.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any],
              let windows = dataObj["windows"] as? [[String: Any]] else {
            return nil
        }
        for w in windows {
            if let wTitle = w["window_title"] as? String, wTitle == title,
               let wId = w["window_id"] as? Int {
                return wId
            }
        }
        // Fallback: partial match
        for w in windows {
            if let wTitle = w["window_title"] as? String, wTitle.contains(title),
               let wId = w["window_id"] as? Int {
                return wId
            }
        }
        return nil
    }

    /// Take a screenshot of the chat window and use Vision OCR to find "View Previous Chats".
    /// Returns the screen coordinates of the text center, or nil if not found.
    private static func findViewPreviousChatsViaOCR(
        windowTitle: String,
        windowPos: CGPoint,
        windowSize: CGSize,
        screenshotPath: String
    ) -> CGPoint? {
        // Get window ID for reliable capture (--app alone can capture hidden sub-windows)
        guard let windowId = getWindowId(title: windowTitle) else {
            return nil
        }

        // Take screenshot using window ID
        let exitCode = shellExec(
            "peekaboo", "image",
            "--window-id", "\(windowId)",
            "--path", screenshotPath
        )
        guard exitCode == 0, FileManager.default.fileExists(atPath: screenshotPath) else {
            return nil
        }

        guard let image = NSImage(contentsOfFile: screenshotPath),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en", "ko"]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }

        guard let observations = request.results else { return nil }

        for observation in observations {
            guard let topCandidate = observation.topCandidates(1).first else { continue }
            let text = topCandidate.string.lowercased()
            if text.contains("view previous") || text.contains("이전 대화") {
                // Bounding box is normalized (0-1), origin at bottom-left
                let box = observation.boundingBox
                let centerX = box.origin.x + box.width / 2
                let centerY = 1.0 - (box.origin.y + box.height / 2)  // Flip Y (Vision uses bottom-left origin)

                // Convert to screen coordinates relative to window
                let screenX = windowPos.x + CGFloat(centerX) * windowSize.width
                let screenY = windowPos.y + CGFloat(centerY) * windowSize.height

                return CGPoint(x: screenX, y: screenY)
            }
        }

        return nil
    }

    // MARK: - Paywall Detection

    /// Check if any popup appeared after clicking "View Previous Chats".
    /// Uses CGWindow API (peekaboo window list) since the paywall popup may not
    /// appear in the AX window list (it's a sheet/panel, not a standard window).
    private static func dismissPaywallIfPresent(app: AXUIElement, chatWindowTitle: String) -> Bool {
        // Use peekaboo window list to get CGWindow-level windows
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["peekaboo", "window", "list", "--app", "KakaoTalk", "-j"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return false }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = json["data"] as? [String: Any],
              let windows = dataObj["windows"] as? [[String: Any]] else {
            return false
        }

        // Expected: Main Window + chat window = 2. Any extra = popup.
        var popupFound = false
        for w in windows {
            let title = w["window_title"] as? String ?? ""
            if title == "KakaoTalk" { continue }       // Main window
            if title == chatWindowTitle { continue }    // Chat window
            popupFound = true
            break
        }

        guard popupFound else { return false }

        // Dismiss popup: Escape key
        shellExec("peekaboo", "type", "--escape", "--app", "KakaoTalk")
        Thread.sleep(forTimeInterval: 0.5)

        return true
    }

    /// Query the current message count for a chat.
    private static func queryMessageCount(db: DatabaseReader, chatId: Int64) -> Int {
        if let result = try? db.rawQuery(
            "SELECT COUNT(*) FROM NTChatMessage WHERE chatId = \(chatId)"
        ), let first = result.first, let count = first[0] as? Int64 {
            return Int(count)
        }
        return 0
    }

    /// Run a shell command, returning its exit code.
    @discardableResult
    private static func shellExec(_ args: String...) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = Array(args)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }
}
