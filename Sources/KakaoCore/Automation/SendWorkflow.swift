import Foundation

/// The send workflow is independent of AX so its safety checks can be tested without launching
/// KakaoTalk or generating keyboard events.
struct SendWindow<Element> {
    let element: Element
    let identifier: String?
    let title: String?
    let isWindow: Bool
}

struct SendChatRow<Element> {
    let element: Element
    /// Nil when the row shows a name that could not be read.
    let name: String?
}

protocol SendUI {
    associatedtype Element

    func prepare() throws
    func windows() -> [SendWindow<Element>]
    func sameElement(_ lhs: Element, _ rhs: Element) -> Bool
    func closeWindow(_ window: Element) -> Bool
    /// The chats in the list. Reading details of every row takes too long, so ask for them by row.
    func chatRows(in mainWindow: Element) throws -> [SendChatRow<Element>]
    func isGroup(_ row: Element) -> Bool
    func isSelfChat(_ row: Element) -> Bool
    /// Open the row, but only if it still shows `label`: the list re-sorts when messages arrive.
    func openChat(_ row: Element, label: String, in mainWindow: Element) throws
    /// Whether the one selected row of the chat list shows `label`.
    func selectedRowShows(_ label: String, in mainWindow: Element) -> Bool
    func inputField(in window: Element) -> Element?
    func focusInput(_ input: Element, in window: Element) throws
    func isFocused(_ input: Element, in window: Element) -> Bool
    func setMessage(_ message: String, in input: Element) -> Bool
    func messageValue(in input: Element) -> String?
    /// Press Return, but only if `targetIsValid` still holds right before the key is posted.
    func pressReturn(validating targetIsValid: () -> Bool) throws
    func wait(_ interval: TimeInterval)
}

/// Opens a chat from the list and proves that the window that opened is that chat.
struct ChatOpener<UI: SendUI> {
    let ui: UI

    /// Close every window but the main one, so a stale chat can never be mistaken for the target.
    func isolateMainWindow() throws -> UI.Element {
        let initial = ui.windows()
        let mains = initial.filter { $0.identifier == "Main Window" && $0.isWindow }
        guard mains.count == 1, let main = mains.first else { throw AutomationError.noWindows }
        guard initial.allSatisfy(\.isWindow) else {
            throw AutomationError.sendFailed("Could not identify all open windows")
        }
        for window in initial where !ui.sameElement(window.element, main.element) {
            guard ui.closeWindow(window.element) else {
                throw AutomationError.sendFailed("Could not close an existing window")
            }
        }
        if initial.count > 1 { ui.wait(0.3) }
        let remaining = ui.windows()
        guard remaining.count == 1, ui.sameElement(remaining[0].element, main.element) else {
            throw AutomationError.sendFailed("An existing window is still open")
        }
        return main.element
    }

    /// Returns the chat window, whose title must belong to the row labelled `title`.
    func open(_ row: UI.Element, title: String, main: UI.Element) throws -> UI.Element {
        try ui.openChat(row, label: title, in: main)
        for _ in 0..<10 {
            ui.wait(0.5)
            if let window = try chatWindow(title: title, main: main) { return window }
        }
        throw AutomationError.sendFailed("The selected chat window did not open")
    }

    /// The single open chat window, or nil when there is none. Throws when it is not `title`.
    ///
    /// The self-chat's window shows only the own name, which a friend's chat can share, so for that
    /// one the row that opened it must also still be selected.
    func chatWindow(title: String, main: UI.Element) throws -> UI.Element? {
        let windows = ui.windows()
        let mains = windows.filter { $0.identifier == "Main Window" }
        guard mains.count == 1, ui.sameElement(mains[0].element, main), windows.allSatisfy(\.isWindow) else {
            throw AutomationError.sendFailed("The main window changed")
        }
        let chats = windows.filter { !ui.sameElement($0.element, main) }
        guard let chat = chats.first else { return nil }
        let isExpected = { (opened: String) in
            if Self.normalize(opened) == Self.normalize(title) { return true }
            guard let ownName = SelfChatLabel.ownName(in: title) else { return false }
            return Self.normalize(opened) == Self.normalize(ownName) && ui.selectedRowShows(title, in: main)
        }
        guard chats.count == 1, let opened = chat.title, isExpected(opened) else {
            throw AutomationError.wrongChatOpened(
                asked: title, opened: chats.map { $0.title ?? "(untitled)" }.joined(separator: ", ")
            )
        }
        return chat.element
    }

    private static func normalize(_ title: String) -> String {
        title.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// How KakaoTalk 26.x labels the self-chat: "My Chatroom, <own name>", in the app's language.
///
/// The own name alone is not enough: a friend's chat can have the same name.
enum SelfChatLabel {
    private static let titles = ["My Chatroom", "나와의 채팅"]

    static func matches(_ name: String?) -> Bool {
        guard let name = name?.precomposedStringWithCanonicalMapping else { return false }
        return titles.contains(name) || ownName(in: name) != nil
    }

    /// The name after "My Chatroom, ", which is the title of the self-chat's window.
    static func ownName(in label: String) -> String? {
        let label = label.precomposedStringWithCanonicalMapping
        guard let prefix = titles.map({ $0 + ", " }).first(where: label.hasPrefix) else { return nil }
        let name = String(label.dropFirst(prefix.count))
        return name.isEmpty ? nil : name
    }
}

struct SendWorkflow<UI: SendUI> {
    let ui: UI

    /// Send and return the full name of the chat that received the message.
    func send(to chatName: String, message: String, selfChat: Bool) throws -> String {
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AutomationError.sendFailed("The message is empty")
        }
        guard selfChat || !chatName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AutomationError.chatNotFound(chatName)
        }

        try ui.prepare()
        let opener = ChatOpener(ui: ui)
        let main = try opener.isolateMainWindow()
        let (row, title) = try pickRow(from: ui.chatRows(in: main), chatName: chatName, selfChat: selfChat)
        let window = try opener.open(row, title: title, main: main)
        guard let input = ui.inputField(in: window) else { throw AutomationError.inputFieldNotFound }

        let targetIsIntact = {
            guard let current = try? opener.chatWindow(title: title, main: main), ui.sameElement(current, window),
                  let currentInput = ui.inputField(in: window), ui.sameElement(currentInput, input) else { return false }
            return ui.isFocused(input, in: window)
        }

        try ui.focusInput(input, in: window)
        guard targetIsIntact() else {
            throw AutomationError.sendFailed("The chat window or input focus changed before typing")
        }
        // Never fall back to global typing: it goes to whatever has focus.
        guard ui.setMessage(message, in: input) else {
            throw AutomationError.sendFailed("Could not write to the message input")
        }
        ui.wait(0.2)
        try ui.pressReturn(validating: { targetIsIntact() && ui.messageValue(in: input) == message })

        // KakaoTalk empties the input once it accepts the message.
        for _ in 0..<10 {
            ui.wait(0.3)
            if (ui.messageValue(in: input) ?? "").isEmpty {
                _ = ui.closeWindow(window)
                return title
            }
        }
        throw AutomationError.sendFailed(
            "Could not confirm that '\(title)' received the message. Check the chat before retrying."
        )
    }

    private func pickRow(
        from rows: [SendChatRow<UI.Element>], chatName: String, selfChat: Bool
    ) throws -> (UI.Element, String) {
        if selfChat {
            // Older KakaoTalk versions mark the row with a badge instead. That takes a slower check.
            var matches = rows.filter { SelfChatLabel.matches($0.name) && !ui.isGroup($0.element) }
            if matches.isEmpty { matches = rows.filter { ui.isSelfChat($0.element) } }
            guard let row = matches.first else { throw AutomationError.chatNotFound("self-chat (나와의 채팅)") }
            guard matches.count == 1, let name = row.name, !name.isEmpty else {
                throw AutomationError.sendFailed("Could not identify the self-chat")
            }
            return (row.element, name)
        }

        // An unreadable row could be a second chat with the same name.
        let named = rows.compactMap { row in
            row.name.flatMap { $0.isEmpty ? nil : (element: row.element, name: $0) }
        }
        guard named.count == rows.count else {
            throw AutomationError.sendFailed("Could not read every chat name, so the recipient cannot be verified")
        }
        switch ChatNameMatcher.pick(chatName, from: named.map(\.name), isGroup: { ui.isGroup(named[$0].element) }) {
        case .found(let index): return named[index]
        case .notFound: throw AutomationError.chatNotFound(chatName)
        case .ambiguous(let names): throw AutomationError.ambiguousChat(chatName, names)
        }
    }
}
