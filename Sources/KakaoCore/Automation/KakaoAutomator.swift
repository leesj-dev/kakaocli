import AppKit
import ApplicationServices
import Foundation

/// Automates KakaoTalk UI for sending messages.
public final class KakaoAutomator {
    public static let bundleId = "com.kakao.KakaoTalkMac"

    public init() {}

    /// Send a message to the one chat `chatName` refers to; see `ChatNameMatcher` for the rules.
    /// Returns the full name of the chat that received it.
    @discardableResult
    public func sendMessage(to chatName: String, message: String, selfChat: Bool = false) throws -> String {
        try SendWorkflow(ui: KakaoSendUI()).send(to: chatName, message: message, selfChat: selfChat)
    }
}

/// Drives the real KakaoTalk window. Keys are posted to KakaoTalk's process only, never globally.
final class KakaoSendUI: SendUI {
    private var app: AXUIElement?

    func prepare() throws {
        let stateBefore = AppLifecycle.detectState()
        try AppLifecycle.ensureReady(credentials: CredentialStore())
        if stateBefore != .loggedIn { wait(2.0) }
        try AXHelpers.activateApp(bundleId: KakaoAutomator.bundleId)
        app = try AXHelpers.appElement(bundleId: KakaoAutomator.bundleId)
    }

    func windows() -> [SendWindow<AXUIElement>] {
        guard let app else { return [] }
        return AXHelpers.windows(app).map {
            SendWindow(element: $0, identifier: AXHelpers.identifier($0),
                       title: AXHelpers.title($0), isWindow: AXHelpers.role($0) == "AXWindow")
        }
    }

    func sameElement(_ lhs: AXUIElement, _ rhs: AXUIElement) -> Bool { CFEqual(lhs, rhs) }
    func closeWindow(_ window: AXUIElement) -> Bool { AXHelpers.closeWindow(window) }
    func wait(_ interval: TimeInterval) { Thread.sleep(forTimeInterval: interval) }

    func chatRows(in mainWindow: AXUIElement) throws -> [SendChatRow<AXUIElement>] {
        guard AXHelpers.selectChatsTab(mainWindow) else {
            throw AutomationError.sendFailed("Could not select the Chats tab")
        }
        guard let table = AXHelpers.chatListTable(mainWindow) else {
            throw AutomationError.sendFailed("Could not find the chat list")
        }
        return AXHelpers.chatRows(table).compactMap { row in
            switch AXHelpers.chatRowLabel(row) {
            case .name(let name): return SendChatRow(element: row, name: name)
            case .unreadable: return SendChatRow(element: row, name: nil)
            case .none: return nil
            }
        }
    }

    func isGroup(_ row: AXUIElement) -> Bool { AXHelpers.isGroupChatRow(row) }
    func isSelfChat(_ row: AXUIElement) -> Bool { AXHelpers.isSelfChatRow(row) }

    /// Reading a long chat list takes many seconds, so another app may be in front by now.
    private func bringToFront() throws {
        guard let app else { throw AutomationError.sendFailed("KakaoTalk is not ready") }
        // macOS may ignore activate() from a background process; the accessibility attribute still works.
        AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, true as CFTypeRef)
        for _ in 0..<20 {
            wait(0.1)
            if frontmostPid() != nil { return }
        }
        throw AutomationError.sendFailed("Could not bring KakaoTalk to the front")
    }

    func openChat(_ row: AXUIElement, label: String, in mainWindow: AXUIElement) throws {
        try bringToFront()
        guard AXHelpers.performAction(mainWindow, kAXRaiseAction as String),
              let table = AXHelpers.chatListTable(mainWindow) else {
            throw AutomationError.sendFailed("Could not activate the chat list")
        }
        wait(0.3)
        guard AXHelpers.selectRow(row, in: table), AXHelpers.focus(table) else {
            throw AutomationError.sendFailed("Could not select the chat in the list")
        }
        wait(0.2)
        // No click fallback: the list re-sorts when messages arrive, so coordinates can hit another chat.
        try pressReturn(validating: {
            self.selectedRow(in: table) == row && AXHelpers.chatRowName(row) == label
                && self.isFocused(table, in: mainWindow)
        })
    }

    func selectedRowShows(_ label: String, in mainWindow: AXUIElement) -> Bool {
        guard let table = AXHelpers.chatListTable(mainWindow), let row = selectedRow(in: table) else { return false }
        return AXHelpers.chatRowName(row) == label
    }

    private func selectedRow(in table: AXUIElement) -> AXUIElement? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(table, kAXSelectedRowsAttribute as CFString, &value) == .success,
              let rows = value as? [AXUIElement], rows.count == 1 else { return nil }
        return rows[0]
    }

    /// The input is the AXTextArea in a scroll area that does not hold the message table.
    func inputField(in window: AXUIElement) -> AXUIElement? {
        let inputs = AXHelpers.children(window)
            .filter { AXHelpers.role($0) == "AXScrollArea" }
            .map { AXHelpers.children($0) }
            .filter { area in !area.contains { AXHelpers.role($0) == "AXTable" } }
            .flatMap { $0.filter { AXHelpers.role($0) == "AXTextArea" } }
        return inputs.count == 1 ? inputs[0] : nil
    }

    func focusInput(_ input: AXUIElement, in window: AXUIElement) throws {
        try bringToFront()
        guard AXHelpers.performAction(window, kAXRaiseAction as String) else {
            throw AutomationError.sendFailed("Could not raise the chat window")
        }
        wait(0.3)
        guard AXHelpers.focus(input) else {
            throw AutomationError.sendFailed("Could not focus the message input")
        }
        wait(0.1)
    }

    func isFocused(_ element: AXUIElement, in window: AXUIElement) -> Bool {
        guard let pid = frontmostPid(), pid > 0,
              let focusedWindow = focused(kAXFocusedWindowAttribute), sameElement(focusedWindow, window),
              let focusedElement = focused(kAXFocusedUIElementAttribute) else { return false }
        return sameElement(focusedElement, element)
    }

    private func focused(_ attribute: String) -> AXUIElement? {
        guard let app else { return nil }
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(app, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// KakaoTalk's process ID, provided it is the frontmost app.
    private func frontmostPid() -> pid_t? {
        guard let app else { return nil }
        // Ask KakaoTalk itself: NSWorkspace's answer goes stale in a process without a running event loop.
        var frontmost: AnyObject?
        guard AXUIElementCopyAttributeValue(app, kAXFrontmostAttribute as CFString, &frontmost) == .success,
              frontmost as? Bool == true else { return nil }
        var pid: pid_t = 0
        return AXUIElementGetPid(app, &pid) == .success ? pid : nil
    }

    func setMessage(_ message: String, in input: AXUIElement) -> Bool { AXHelpers.setValue(input, message) }
    func messageValue(in input: AXUIElement) -> String? { AXHelpers.value(input) }

    func pressReturn(validating targetIsValid: () -> Bool) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: false) else {
            throw AutomationError.sendFailed("Could not create a key event")
        }
        guard targetIsValid(), let pid = frontmostPid() else {
            throw AutomationError.sendFailed("The target or focus changed before pressing Return")
        }
        down.postToPid(pid)
        up.postToPid(pid)
    }
}

public enum AutomationError: Error, CustomStringConvertible {
    case noWindows
    case chatNotFound(String)
    case ambiguousChat(String, [String])
    case wrongChatOpened(asked: String, opened: String)
    case inputFieldNotFound
    case sendFailed(String)

    public var description: String {
        switch self {
        case .noWindows:
            return "KakaoTalk has no identifiable main window"
        case .chatNotFound(let name):
            return "Chat '\(name)' not found in the chat list. Chats inside a folder, or hidden by the list's filter, cannot be opened."
        case .ambiguousChat(let name, let candidates):
            let list = candidates.map { "  - \($0)" }.joined(separator: "\n")
            return "Chat name '\(name)' matches \(candidates.count) chats — use the full name:\n\(list)"
        case .wrongChatOpened(let asked, let opened):
            return "Expected the chat '\(asked)' but '\(opened)' opened"
        case .inputFieldNotFound:
            return "Could not find the message input field"
        case .sendFailed(let msg):
            return "Failed to send message: \(msg)"
        }
    }
}
