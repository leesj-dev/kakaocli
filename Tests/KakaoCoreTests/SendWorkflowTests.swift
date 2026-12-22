import Foundation
import Testing
@testable import KakaoCore

private final class FakeSendUI: SendUI {
    static func window(_ id: String, title: String? = nil, isWindow: Bool = true) -> SendWindow<String> {
        SendWindow(element: id, identifier: id == "main" ? "Main Window" : nil, title: title, isWindow: isWindow)
    }
    static func row(_ element: String, _ name: String?) -> SendChatRow<String> {
        SendChatRow(element: element, name: name)
    }

    var currentWindows = [window("main")]
    var rows = [row("alice-row", "Alice")]
    var openedWindows = [window("main"), window("alice-window", title: "Alice")]
    var closeReportsSuccess = true
    var closeRemovesWindow = true
    var focused = true
    var inputAvailable = true
    var setSucceeds = true
    var acceptsMessage = true
    var storedMessage: String? = ""
    var openedRows: [String] = []
    var writes: [String] = []
    var returnCount = 0
    var selectedLabel: String?
    var afterOpen: (() -> Void)?
    var afterSet: (() -> Void)?
    var beforeReturn: (() -> Void)?

    func prepare() throws {}
    func windows() -> [SendWindow<String>] { currentWindows }
    func sameElement(_ lhs: String, _ rhs: String) -> Bool { lhs == rhs }
    func wait(_ interval: TimeInterval) {}
    func closeWindow(_ window: String) -> Bool {
        if closeRemovesWindow { currentWindows.removeAll { $0.element == window } }
        return closeReportsSuccess
    }
    func chatRows(in mainWindow: String) throws -> [SendChatRow<String>] { rows }
    func isGroup(_ row: String) -> Bool { row.hasPrefix("team") }
    func isSelfChat(_ row: String) -> Bool { row.hasPrefix("me") }
    func selectedRowShows(_ label: String, in mainWindow: String) -> Bool { selectedLabel == label }
    func openChat(_ row: String, label: String, in mainWindow: String) throws {
        openedRows.append(row)
        selectedLabel = label
        afterOpen?()
        currentWindows = openedWindows
    }
    func inputField(in window: String) -> String? { inputAvailable ? window + "-input" : nil }
    func focusInput(_ input: String, in window: String) throws {}
    func isFocused(_ input: String, in window: String) -> Bool { focused }
    func setMessage(_ message: String, in input: String) -> Bool {
        writes.append(input)
        if setSucceeds { storedMessage = message }
        afterSet?()
        return setSucceeds
    }
    func messageValue(in input: String) -> String? { storedMessage }
    func pressReturn(validating targetIsValid: () -> Bool) throws {
        beforeReturn?()
        guard targetIsValid() else { throw AutomationError.sendFailed("Target changed") }
        returnCount += 1
        if acceptsMessage { storedMessage = "" }
    }

    func send(to name: String = "Alice", _ message: String = "hello", me: Bool = false) throws -> String {
        try SendWorkflow(ui: self).send(to: name, message: message, selfChat: me)
    }
}

@Test func sendDeliversToTheMatchedChatAndReportsItsFullName() throws {
    let ui = FakeSendUI()
    #expect(try ui.send(to: "ali") == "Alice")
    #expect(ui.openedRows == ["alice-row"] && ui.writes == ["alice-window-input"] && ui.returnCount == 1)
    #expect(ui.currentWindows.map(\.element) == ["main"])
}

@Test func sendPrefersTheExactNameOverAnEarlierSubstring() throws {
    let ui = FakeSendUI()
    ui.rows.insert(FakeSendUI.row("team-row", "Alice's team"), at: 0)
    #expect(try ui.send() == "Alice")
}

@Test func sendPrefersTheOneDirectChatAmongSubstringMatches() throws {
    let ui = FakeSendUI()
    ui.rows.insert(FakeSendUI.row("team-row", "Alice's team"), at: 0)
    #expect(try ui.send(to: "ali") == "Alice")
}

/// Every setup must stop before a chat is opened.
@Test(arguments: ["duplicate", "missing", "unreadable", "empty message", "close fails", "close ignored", "odd window"])
func sendRefusesBeforeOpeningAChat(problem: String) {
    let ui = FakeSendUI()
    var text = "hello"
    switch problem {
    case "duplicate": ui.rows.append(FakeSendUI.row("second", "Alice"))
    case "missing": ui.rows = [FakeSendUI.row("bob-row", "Bob")]
    case "unreadable": ui.rows.append(FakeSendUI.row("unknown", nil))
    case "empty message": text = " \n"
    case "odd window": ui.currentWindows.append(FakeSendUI.window("app", isWindow: false))
    default:
        ui.currentWindows.append(FakeSendUI.window("stale", title: "Alice"))
        ui.closeRemovesWindow = false
        ui.closeReportsSuccess = problem == "close ignored"
    }
    #expect(throws: AutomationError.self) { try ui.send(text) }
    #expect(ui.openedRows.isEmpty && ui.writes.isEmpty && ui.returnCount == 0)
}

/// Every setup must stop before anything is typed.
@Test(arguments: ["other chat", "substring title", "no title", "extra window", "no window", "no focus", "no input"])
func sendRefusesBeforeTyping(problem: String) {
    let ui = FakeSendUI()
    let main = FakeSendUI.window("main")
    switch problem {
    case "other chat": ui.openedWindows = [main, FakeSendUI.window("w", title: "Bob")]
    case "substring title": ui.openedWindows = [main, FakeSendUI.window("w", title: "Alice's team")]
    case "no title": ui.openedWindows = [main, FakeSendUI.window("w")]
    case "extra window": ui.openedWindows.append(FakeSendUI.window("popup", title: "Settings"))
    case "no window": ui.openedWindows = [main]
    case "no focus": ui.focused = false
    default: ui.inputAvailable = false
    }
    #expect(throws: AutomationError.self) { try ui.send() }
    #expect(ui.writes.isEmpty && ui.returnCount == 0)
}

@Test(arguments: ["focus", "window", "title", "text", "main"], [false, true])
func sendRechecksTheTargetRightBeforeReturn(change: String, atReturn: Bool) {
    let ui = FakeSendUI()
    let apply = { [unowned ui] in
        let main = FakeSendUI.window("main")
        switch change {
        case "focus": ui.focused = false
        case "window": ui.currentWindows = [main, FakeSendUI.window("replacement", title: "Alice")]
        case "title": ui.currentWindows = [main, FakeSendUI.window("alice-window", title: "Bob")]
        case "main": ui.currentWindows = [FakeSendUI.window("alice-window", title: "Alice")]
        default: ui.storedMessage = "something else"
        }
    }
    if atReturn { ui.beforeReturn = apply } else { ui.afterSet = apply }
    #expect(throws: AutomationError.self) { try ui.send() }
    #expect(ui.writes.count == 1 && ui.returnCount == 0)
}

@Test func sendDoesNotPressReturnWhenWritingFails() {
    let ui = FakeSendUI()
    ui.setSucceeds = false
    #expect(throws: AutomationError.self) { try ui.send() }
    #expect(ui.returnCount == 0)
}

@Test func sendReportsAnUnconfirmedDelivery() {
    let ui = FakeSendUI()
    ui.acceptsMessage = false
    #expect(throws: AutomationError.self) { try ui.send() }
    #expect(ui.returnCount == 1)
}

@Test func selfChatIsFoundByItsBadge() throws {
    let ui = FakeSendUI()
    ui.rows.append(FakeSendUI.row("me-row", "나"))
    ui.openedWindows = [FakeSendUI.window("main"), FakeSendUI.window("me-window", title: "나")]
    #expect(try ui.send(to: "_", me: true) == "나")
    #expect(ui.openedRows == ["me-row"])

    ui.rows.append(FakeSendUI.row("me-row-2", "나2"))
    #expect(throws: AutomationError.self) { try ui.send(to: "_", me: true) }
}

@Test(arguments: ["My Chatroom, Alice", "나와의 채팅, Alice", "나와의 채팅"])
func selfChatIsFoundByItsLabelNotByTheOwnName(label: String) throws {
    let ui = FakeSendUI()  // already lists a friend who is also called Alice
    ui.rows.append(FakeSendUI.row("team-row", "My Chatroom, team"))
    ui.rows.append(FakeSendUI.row("self-row", label))
    ui.openedWindows = [FakeSendUI.window("main"), FakeSendUI.window("self-window", title: label)]
    #expect(try ui.send(to: "_", me: true) == label)
    #expect(ui.openedRows == ["self-row"])
}

@Test func selfChatIsRefusedWhenItCannotBeIdentified() {
    let missing = FakeSendUI()
    #expect(throws: AutomationError.self) { try missing.send(to: "_", me: true) }

    let twice = FakeSendUI()
    twice.rows = [FakeSendUI.row("a", "My Chatroom, Alice"), FakeSendUI.row("b", "나와의 채팅")]
    #expect(throws: AutomationError.self) { try twice.send(to: "_", me: true) }
    #expect(missing.openedRows.isEmpty && twice.openedRows.isEmpty)
}

@Test func selfChatWindowTitledWithTheOwnNameNeedsItsRowSelected() throws {
    let ui = FakeSendUI()
    ui.rows.append(FakeSendUI.row("self-row", "My Chatroom, Alice"))
    ui.openedWindows = [FakeSendUI.window("main"), FakeSendUI.window("self-window", title: "Alice")]
    #expect(try ui.send(to: "_", me: true) == "My Chatroom, Alice")
    #expect(ui.writes == ["self-window-input"] && ui.returnCount == 1)

    // The list moved and the friend called Alice opened instead.
    let moved = FakeSendUI()
    moved.rows.append(FakeSendUI.row("self-row", "My Chatroom, Alice"))
    moved.afterOpen = { moved.selectedLabel = "Alice" }
    #expect(throws: AutomationError.self) { try moved.send(to: "_", me: true) }
    #expect(moved.writes.isEmpty && moved.returnCount == 0)
}
