import XCTest

/// Walks the main flow against the mock server (`Tools/MockServer/mock_server.py` on port 8080):
/// add the server, open its model, send, stream, thinking, and text attachments.
///
/// Start the mock server first, and uninstall the app so it starts without servers:
///
///     python3 Tools/MockServer/mock_server.py --port 8080 --vision --tps 80
///     xcrun simctl uninstall booted local.localagent.app   # or your bundle ID from Config/Local.xcconfig
///
/// Projects set their Linux up from the network; to use a local Alpine image instead, run
/// `Tools/fetch-test-rootfs.sh` and pass `TEST_RUNNER_LOCALAGENT_LINUX_ARCHIVE=<its path>` to xcodebuild.
///
/// Each flow starts from the first-launch screen, so run one test per fresh install.
@MainActor
final class SmokeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["LOCALAGENT_NO_BACKGROUND_LOCATION"] = "1"
        if let archive = ProcessInfo.processInfo.environment["LOCALAGENT_LINUX_ARCHIVE"] {
            app.launchEnvironment["LOCALAGENT_LINUX_ARCHIVE"] = archive
        }
        app.launch()
    }

    /// The agent runs a command in the project's Linux: the mock model calls run_command, the user
    /// allows it, and the command's output comes back in the reply.
    func testAgentRunsACommandInLinux() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["SERVER_ADDRESS"]?.isEmpty == false, "Runs against the mock server only")
        createProject(named: "Agent Test", server: "127.0.0.1:8080", model: "mock-qwen3-8b")
        send("agent: write out.txt")
        let allow = app.buttons["Allow Once"]
        XCTAssertTrue(allow.waitForExistence(timeout: 30), "The agent should ask before running a command")
        snapshot("agent-permission")
        allow.tap()
        // The mock model answers with the tool's output: `exit 0` and what `cat out.txt` printed.
        XCTAssertTrue(element(labelContaining: "agent-ok").waitForExistence(timeout: 120), "The command's output from Linux should come back")
        snapshot("agent-result")

        // The project's terminal is a shell in the same folder: the agent's file is there.
        app.buttons["Terminal"].firstMatch.tap()
        let terminal = app.descendants(matching: .any)["Terminal"].firstMatch
        XCTAssertTrue(terminal.waitForExistence(timeout: 10), "The terminal should open")
        let prompt = NSPredicate(format: "value CONTAINS '/projects/agent-test'")
        XCTAssertTrue(waitFor(terminal, prompt, timeout: 30), "The shell should start in the project folder")
        terminal.tap()
        terminal.typeText("cat out.txt; echo $((6*7))\n")
        XCTAssertTrue(waitFor(terminal, NSPredicate(format: "value CONTAINS 'agent-ok' AND value CONTAINS '42'"), timeout: 30),
                      "The terminal should show the agent's file and run commands; it shows: \(terminal.value as? String ?? "")")
        snapshot("terminal")
    }

    private func waitFor(_ element: XCUIElement, _ predicate: NSPredicate, timeout: TimeInterval) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: element)], timeout: timeout) == .completed
    }

    func testAddServerChatAndAttachments() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["SERVER_ADDRESS"]?.isEmpty == false, "Runs against the mock server only")
        addMockServer()

        // Plain reply.
        send("Hello there")
        XCTAssertTrue(element(labelContaining: "short answer").waitForExistence(timeout: 15), "The mock reply should appear")
        // The chat's own bar: model name with the server as subtitle (the back button also reads
        // "mock-qwen3-8b", so the subtitle tells them apart).
        XCTAssertTrue(chatTitle.exists, "The chat's title should be the project's name")
        XCTAssertTrue(chatBar.staticTexts["mock-qwen3-8b"].exists, "The chat's subtitle should be the model's name")
        XCTAssertFalse(chatBar.buttons["Done"].exists, "The hidden inspector's toolbar shouldn't show")
        snapshot("reply")

        // Reasoning in a separate field.
        send("think about it")
        XCTAssertTrue(app.buttons.containing(NSPredicate(format: "label BEGINSWITH 'Thought'")).firstMatch.waitForExistence(timeout: 20))
        snapshot("thinking")

        // A long paste becomes a text attachment that opens in the editor.
        UIPasteboard.general.string = String(repeating: "Some pasted line with \"quotes\".\n", count: 200)
        let message = app.textViews["Message"].exists ? app.textViews["Message"] : app.textFields["Message"]
        message.tap()
        let chip = app.buttons["Pasted text.txt"]
        // The pasteboard reaches the app with a delay, and tapping a focused field can open the
        // edit menu instead, which takes the key press.
        for _ in 0..<3 where !chip.exists {
            if app.menuItems["Paste"].exists {
                app.menuItems["Paste"].tap()
            } else {
                message.typeKey("v", modifierFlags: .command)
            }
            _ = chip.waitForExistence(timeout: 2)
        }
        XCTAssertTrue(chip.waitForExistence(timeout: 5), "Long pasted text should become an attachment")
        chip.tap()
        XCTAssertTrue(app.navigationBars["Pasted text.txt"].waitForExistence(timeout: 5))
        snapshot("attachment-editor")
        app.buttons["Cancel"].tap()

        // Chat settings: what the next request sends (nothing set yet).
        openInspector()
        if !app.buttons["Done"].exists {
            // iPad: the inspector is a column, and the chat keeps its title.
            XCTAssertTrue(chatTitle.exists, "The open inspector shouldn't replace the chat's title")
        }
        snapshot("inspector-top")
        let sends = element(labelContaining: "No thinking or sampling fields")
        for _ in 0..<4 where !sends.exists { settingsList.swipeUp(velocity: .slow) }
        snapshot("inspector")
        XCTAssertTrue(sends.exists, "Nothing set: the request carries no thinking or sampling fields")
        closeInspector()

        // Without a template, Thinking offers the standard levels, sent as reasoning_effort.
        chooseThinking("Off")
        send("think about it again")
        XCTAssertTrue(element(labelContaining: "Without thinking").waitForExistence(timeout: 20), "Off should reach the server")

        // With the model's chat template, Thinking offers the template's own options.
        openInspector()
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Chat Template'")).firstMatch.tap()
        let editor = app.textViews.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 5))
        UIPasteboard.general.string = Self.qwenStyleTemplate
        editor.tap()
        let analyze = app.buttons["Analyze Pasted Template"]
        for _ in 0..<3 where !analyze.isEnabled {
            if app.menuItems["Paste"].exists { app.menuItems["Paste"].tap() } else { editor.typeKey("v", modifierFlags: .command) }
            sleep(1)
        }
        analyze.tap()
        XCTAssertTrue(element(labelContaining: "chat_template_kwargs.enable_thinking").waitForExistence(timeout: 5))
        snapshot("template-analyzed")
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Use for'")).firstMatch.tap()
        XCTAssertTrue(element(labelContaining: "enable_thinking: Off, On").waitForExistence(timeout: 5))
        snapshot("template-used")
        closeInspector()

        chooseThinking("Off")
        send("think once more")
        XCTAssertTrue(element(labelContaining: "Without thinking").waitForExistence(timeout: 20))
        chooseThinking("On")
        send("think one last time")
        // Earlier rows scroll out of the tree, so look for the latest reply's thinking and answer.
        XCTAssertTrue(element(labelContaining: "After thinking").waitForExistence(timeout: 20), "On should think again")
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Thought'")).firstMatch.exists)
        snapshot("thinking-template")
    }

    /// A Qwen3-style template: `enable_thinking`, on unless set to false.
    static let qwenStyleTemplate = """
    {%- for message in messages %}<|im_start|>{{ message.role }}
    {{ message.content }}<|im_end|>
    {% endfor %}{%- if add_generation_prompt %}<|im_start|>assistant
    {% if enable_thinking is defined and enable_thinking is false %}<think>

    </think>

    {% endif %}{%- endif %}
    """

    /// Picks a Thinking option in the message box.
    private func chooseThinking(_ label: String) {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Thinking'")).firstMatch.tap()
        let option = app.buttons[label].firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5), "The Thinking menu should offer \(label)")
        option.tap()
    }

    override func record(_ issue: XCTIssue) {
        snapshot("failure")
        if let directory = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"] {
            try? app.debugDescription.write(toFile: directory + "/failure.txt", atomically: true, encoding: .utf8)
        }
        super.record(issue)
    }

    /// A real server, given as `TEST_RUNNER_SERVER_ADDRESS=host:port/v1` to xcodebuild: add it,
    /// open its first model and get one reply.
    func testRealServer() throws {
        let address = try XCTUnwrap(ProcessInfo.processInfo.environment["SERVER_ADDRESS"].flatMap { $0.isEmpty ? nil : $0 },
                                    "Set TEST_RUNNER_SERVER_ADDRESS to run this test")
        addServer(address, model: nil)
        send("Reply with one short sentence about the sea.")
        // The finished speed line has a duration ("74.8 · 44 tok · 986 ms"); while streaming it doesn't.
        let finished = app.buttons.matching(NSPredicate(format: "label CONTAINS ' tok · '")).firstMatch
        XCTAssertTrue(finished.waitForExistence(timeout: 180), "The reply should finish")
        XCTAssertFalse(element(labelContaining: "Thinking…").exists, "Thinking should have ended")
        app.swipeDown()
        snapshot("real-reply")
    }

    // MARK: Steps

    private func addMockServer() {
        createProject(named: "Smoke", server: "127.0.0.1:8080", model: "mock-qwen3-8b")
    }

    /// From the first-launch New Project sheet: adds the server at `server`, picks `model` (or the
    /// first one listed), names the project and creates it.
    private func createProject(named name: String, server: String, model: String?) {
        let addServerButton = app.buttons["modelChooser.addServer"]
        XCTAssertTrue(addServerButton.waitForExistence(timeout: 15), "The first launch should show New Project")
        addServerButton.tap()
        addServer(server, model: model)
        let nameField = app.textFields["Project Name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10), "New Project should come back with the model chosen")
        nameField.tap()
        nameField.typeText(name)
        snapshot("new-project")
        app.buttons["Create"].tap()
    }

    /// Connects to `address` in the Add Server sheet and picks `model` (or the first one listed).
    private func addServer(_ address: String, model: String?) {
        let field = app.textFields["192.168.1.20:8000/v1"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "Add Server should show Connect to a Server")
        field.tap()
        field.typeText(address)
        app.buttons["Connect"].tap()
        XCTAssertTrue(app.navigationBars["Choose a Model"].waitForExistence(timeout: 20), "The server should answer")
        let row = model.map { name in app.buttons.containing(NSPredicate(format: "label CONTAINS %@", name)).firstMatch }
            ?? app.collectionViews.firstMatch.buttons.element(boundBy: 0)
        XCTAssertTrue(row.waitForExistence(timeout: 20), "The server's models should be listed")
        snapshot("models")
        row.tap()
    }

    private func send(_ text: String) {
        let message = app.textViews["Message"].exists ? app.textViews["Message"] : app.textFields["Message"]
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        message.tap()
        message.typeText(text)
        app.buttons["Send"].tap()
    }

    /// The chat's navigation bar (on iPad, the chat list's bar is there too).
    private var chatBar: XCUIElement {
        app.navigationBars.containing(NSPredicate(format: "label == 'Chat Settings'")).firstMatch
    }

    /// The chat's title: the project's name (the back button on iPhone reads the same).
    private var chatTitle: XCUIElement {
        chatBar.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Smoke' AND identifier != 'BackButton'")).firstMatch
    }

    /// The chat settings list (on iPad, not the chat list next to it).
    private var settingsList: XCUIElement {
        app.collectionViews.containing(NSPredicate(format: "label BEGINSWITH 'Chat Template'")).firstMatch
    }

    /// A sheet on iPhone (expanded to full height), a column on iPad.
    private func openInspector() {
        app.buttons["Chat Settings"].firstMatch.tap()
        XCTAssertTrue(element(labelContaining: "Agent Permissions").waitForExistence(timeout: 5), "The settings should open with the project section")
        if app.navigationBars["Settings"].exists { app.navigationBars["Settings"].swipeUp() }
    }

    private func closeInspector() {
        if app.buttons["Done"].exists {
            app.buttons["Done"].tap()
        } else {
            app.buttons["Chat Settings"].firstMatch.tap()
        }
    }

    private func element(labelContaining text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let directory = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"] {
            try? app.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(name).png"))
        }
    }
}
