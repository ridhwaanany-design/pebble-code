import AppKit
import XCTest

/// Drives an offscreen CodeTextView with synthesized key events, the way VimHarness does,
/// and reads what the completion list holds.
@MainActor
final class EditorHarness {
    let window: NSWindow
    let tv: CodeTextView
    /// Rows the popup shows without scrolling.
    static let visibleRows = 8

    init(scroll: NSScrollView, tv: CodeTextView) {
        _ = NSApplication.shared
        self.tv = tv
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        scroll.frame = window.contentView!.bounds
        scroll.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(scroll)
        tv.frame = NSRect(x: 0, y: 0, width: scroll.contentSize.width, height: 600)
        tv.vim.pasteboard = VimHarness.pasteboard
        tv.vim.beepsEnabled = false
        window.makeFirstResponder(tv)
    }

    convenience init(text: String) {
        let (scroll, tv) = CodeTextView.make()
        self.init(scroll: scroll, tv: tv)
        load(text)
    }

    deinit {
        MainActor.assumeIsolated { window.close() }
    }

    /// Replaces the whole text through the normal edit path (so the host hears about it);
    /// a "|" marks where the caret goes.
    func load(_ marked: String) {
        tv.completion.hide()
        let caret = (marked as NSString).range(of: "|").location
        let text = marked.replacingOccurrences(of: "|", with: "")
        tv.replace(NSRange(location: 0, length: (tv.string as NSString).length), with: text)
        tv.setSelectedRange(NSRange(location: caret == NSNotFound ? 0 : caret, length: 0))
        tv.vim.reset()
        if tv.vimEnabled { tv.vim.didClick() }   // as a click would (it clamps the caret to normal mode)
    }

    var text: String { tv.string }
    var caret: Int { tv.selectedRange().location }
    var popupVisible: Bool { tv.completion.isVisible }
    var items: [CompletionItem] { tv.completion.items }
    var names: [String] { items.map(\.filterText) }

    /// The text of the caret's line, and the caret's offset in it.
    var currentLine: (text: String, column: Int) {
        let r = tv.rangeOfLine(tv.currentLine)
        return ((tv.string as NSString).substring(with: r), caret - r.location)
    }

    // MARK: Keys

    func event(_ token: String) -> NSEvent {
        var keyCode: UInt16 = 0x7f
        var chars = token, ignoring = token
        var mods: NSEvent.ModifierFlags = []
        if token.count > 1, token.hasPrefix("<") {
            let name = String(token.dropFirst().dropLast())
            switch name {
            case "Esc": (keyCode, chars) = (53, "\u{1b}")
            case "CR": (keyCode, chars) = (36, "\r")
            case "BS": (keyCode, chars) = (51, "\u{7f}")
            case "Tab": (keyCode, chars) = (48, "\t")
            case "Space": (keyCode, chars) = (49, " ")
            case "lt": (keyCode, chars) = (50, "<")
            case "Left": (keyCode, chars, mods) = (123, "\u{F702}", [.function, .numericPad])
            case "Right": (keyCode, chars, mods) = (124, "\u{F703}", [.function, .numericPad])
            case "Down": (keyCode, chars, mods) = (125, "\u{F701}", [.function, .numericPad])
            case "Up": (keyCode, chars, mods) = (126, "\u{F700}", [.function, .numericPad])
            default:
                if name.hasPrefix("C-"), name.count == 3, let c = name.last, let a = c.asciiValue {
                    let ctrl = c == " " ? " " : String(Character(UnicodeScalar(a & 0x1f)))
                    return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.control], timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, characters: ctrl,
                                            charactersIgnoringModifiers: String(c), isARepeat: false, keyCode: c == " " ? 49 : 0x7f)!
                }
            }
            ignoring = chars
        } else if let c = token.first, c.isUppercase {
            mods = [.shift]
        }
        return NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                                windowNumber: window.windowNumber, context: nil, characters: chars,
                                charactersIgnoringModifiers: ignoring, isARepeat: false, keyCode: keyCode)!
    }

    /// Types keys one event at a time ("loc", "<Down><CR>", "<C-n>", "<C-Space>").
    func type(_ keys: String) {
        var tokens: [String] = []
        let chars = Array(keys)
        var i = 0
        while i < chars.count {
            if chars[i] == "<", let close = chars[i...].firstIndex(of: ">"), close > i + 1 {
                tokens.append(String(chars[i...close]))
                i = close + 1
            } else {
                tokens.append(String(chars[i]))
                i += 1
            }
        }
        for t in tokens {
            tv.keyDown(with: event(t == "<C-Space>" ? "<C- >" : t))
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.0005))
        }
    }

    // MARK: Waiting

    func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds)) }

    @discardableResult
    func wait(_ timeout: TimeInterval = 8, until condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { return false }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
        }
        return true
    }

    /// Waits for the list to show `name`, then for any reply still in flight to land.
    @discardableResult
    func waitForItem(_ name: String, timeout: TimeInterval = 8) -> Bool {
        let ok = wait(timeout) { popupVisible && names.contains(name) }
        spin(0.25)
        return ok && popupVisible && names.contains(name)
    }
}

/// Runs async main-actor work from a synchronous test, turning the run loop meanwhile.
@MainActor
func runAsync<T>(timeout: TimeInterval = 120, _ body: @escaping @MainActor () async -> T) -> T? {
    var result: T?
    var done = false
    Task { @MainActor in result = await body(); done = true }
    let end = Date().addingTimeInterval(timeout)
    while !done, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01)) }
    return result
}

/// A throwaway Pebble C project with clangd running on it, opened in a real Workspace and
/// EditorCoordinator (the app's own routing), outside the repo. Never builds or installs.
@MainActor
final class ClangdFixture {
    static var shared: ClangdFixture?
    let base: URL
    let root: URL
    let workspace: Workspace
    let coordinator: EditorCoordinator
    let doc: EditorDocument
    let harness: EditorHarness
    let jsDoc: EditorDocument
    let jsHarness: EditorHarness

    static let source = """
    #include <pebble.h>

    typedef struct {
      int hour_value;
      GColor face_color;
    } ClockState;

    static Window *s_window;
    static TextLayer *s_text_layer;
    static int s_tick_count;
    static ClockState s_state;
    {FILE}
    static void prv_update(ClockState *state, int minutes_elapsed) {
      int local_counter = 0;
      GRect frame_bounds = GRect(0, 0, 10, 10);
    {BODY}
    }

    int main(void) {
      prv_update(&s_state, 1);
    }

    """

    static func text(body: String = "  |", fileScope: String = "") -> String {
        source.replacingOccurrences(of: "{BODY}", with: body).replacingOccurrences(of: "{FILE}", with: fileScope)
    }

    static func get() throws -> ClangdFixture {
        if let shared { return shared }
        guard let pebble = Toolchain.shared.pebble, Toolchain.shared.sdkRoot != nil else {
            throw XCTSkip("The Pebble SDK isn't installed")
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("PebbleCodeCompletionTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let made = runAsync { await ProcessRunner.run(pebble, ["new-project", "--c", "probe"], cwd: base) }
        let root = base.appendingPathComponent("probe")
        let file = root.appendingPathComponent("src/c/probe.c")
        guard made?.status == 0, FileManager.default.fileExists(atPath: file.path) else {
            throw XCTSkip("pebble new-project failed: \(made?.output ?? "timed out")")
        }
        try text().replacingOccurrences(of: "|", with: "").write(to: file, atomically: true, encoding: .utf8)
        let jsDir = root.appendingPathComponent("src/pkjs")
        try FileManager.default.createDirectory(at: jsDir, withIntermediateDirectories: true)
        let js = jsDir.appendingPathComponent("index.js"), util = jsDir.appendingPathComponent("util.js")
        try "var temperature = 0;\nvar id = 1;\n".write(to: js, atomically: true, encoding: .utf8)
        try "function formatReading(value) { return value; }\n".write(to: util, atomically: true, encoding: .utf8)

        let workspace = Workspace()
        _ = runAsync { await workspace.clangd.start(projectRoot: root, platform: "emery"); return true }
        workspace.open(util)
        workspace.open(js)
        workspace.open(file)
        let coordinator = EditorCoordinator(workspace: workspace)
        let docs = workspace.openDocuments
        guard let doc = docs.first(where: { $0.language == .c }), let jsDoc = docs.first(where: { $0.url.lastPathComponent == "index.js" })
        else { throw XCTSkip("couldn't open the probe files") }
        coordinator.show(jsDoc)
        coordinator.show(doc)
        // Not in a project, so the Workspace opened them read-only; the editor is what's under test.
        let tv = coordinator.textView(for: doc)!, jsTV = coordinator.textView(for: jsDoc)!
        tv.isEditable = true
        jsTV.isEditable = true
        let fixture = ClangdFixture(base: base, root: root, workspace: workspace, coordinator: coordinator, doc: doc,
                                    harness: EditorHarness(scroll: tv.enclosingScrollView!, tv: tv),
                                    jsDoc: jsDoc, jsHarness: EditorHarness(scroll: jsTV.enclosingScrollView!, tv: jsTV))
        // Wait until clangd has built the SDK preamble and indexed it.
        fixture.harness.load(text(body: "  text_layer_cr|"))
        let warm = fixture.harness.wait(60) {
            let line = fixture.harness.tv.currentLine - 1
            let items = runAsync(timeout: 5) {
                await workspace.clangd.completions(doc.url, line: line, character: 15)
            } ?? []
            return items.contains { $0.insertText == "text_layer_create" }
        }
        guard warm else { throw XCTSkip("clangd never returned SDK completions") }
        shared = fixture
        return fixture
    }

    private init(base: URL, root: URL, workspace: Workspace, coordinator: EditorCoordinator, doc: EditorDocument,
                 harness: EditorHarness, jsDoc: EditorDocument, jsHarness: EditorHarness) {
        self.base = base
        self.root = root
        self.workspace = workspace
        self.coordinator = coordinator
        self.doc = doc
        self.harness = harness
        self.jsDoc = jsDoc
        self.jsHarness = jsHarness
    }

    static func tearDown() {
        guard let f = shared else { return }
        f.workspace.clangd.stop()
        try? FileManager.default.removeItem(at: f.base)
        shared = nil
    }
}

/// Settings the editor reads from UserDefaults, set in memory only (the argument domain) for one test.
enum TestDefaults {
    /// The argument domain as the test process started with it. (Removing the domain doesn't take
    /// effect, so it's put back instead; otherwise a test's "vimMode" outranks later tests' settings.)
    private static let original = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)

    static func set(_ values: [String: Any]) {
        UserDefaults.standard.setVolatileDomain(original.merging(values) { $1 }, forName: UserDefaults.argumentDomain)
    }
    static func reset() {
        UserDefaults.standard.setVolatileDomain(original, forName: UserDefaults.argumentDomain)
    }
}

// MARK: - Real clangd

/// Completion against a real clangd on a throwaway Pebble project, through the app's own
/// Workspace → EditorCoordinator → ClangdService → LSPClient path.
final class CompletionClangdTests: XCTestCase {
    override func setUp() { TestDefaults.set(["vimMode": false]) }
    override func tearDown() { TestDefaults.reset() }
    override class func tearDown() { MainActor.assumeIsolated { ClangdFixture.tearDown() } }

    /// Types `typed` at the caret of a fresh buffer and checks `want` is offered on a visible row.
    @MainActor
    @discardableResult
    private func expect(_ typed: String, offers want: String, body: String = "  |", fileScope: String = "",
                        first: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws -> EditorHarness {
        let h = try ClangdFixture.get().harness
        h.load(ClangdFixture.text(body: body, fileScope: fileScope))
        h.type(typed)
        let shown = h.waitForItem(want)
        let rank = h.names.firstIndex(of: want)
        XCTAssertTrue(shown, "typing \(typed.debugDescription): \(want) not offered; list \(h.names.prefix(12))", file: file, line: line)
        if let rank {
            XCTAssertLessThan(rank, first ? 1 : EditorHarness.visibleRows,
                              "typing \(typed.debugDescription): \(want) is row \(rank); list \(h.names.prefix(12))", file: file, line: line)
        }
        return h
    }

    func testLocalVariableAfterOneTwoThreeCharacters() throws {
        try MainActor.assumeIsolated {
            for typed in ["l", "lo", "loc", "local_c"] { try expect(typed, offers: "local_counter", first: true) }
            let h = try ClangdFixture.get().harness
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "  local_counter")
            XCTAssertEqual(h.currentLine.column, 15)
            XCTAssertFalse(h.popupVisible)
        }
    }

    func testFunctionParameter() throws {
        try MainActor.assumeIsolated {
            for typed in ["m", "mi", "min", "minutes_"] { try expect(typed, offers: "minutes_elapsed", first: true) }
            for typed in ["st", "sta"] { try expect(typed, offers: "state", first: true) }
        }
    }

    func testFileScopeStatics() throws {
        try MainActor.assumeIsolated {
            for typed in ["s", "s_", "s_t", "s_ti"] { try expect(typed, offers: "s_tick_count") }
            try expect("s_ti", offers: "s_tick_count", first: true)
            try expect("te", offers: "s_text_layer")
            try expect("s_w", offers: "s_window", first: true)
        }
    }

    func testLocalStructVariable() throws {
        try MainActor.assumeIsolated {
            try expect("f", offers: "frame_bounds")
            for typed in ["fr", "fra"] { try expect(typed, offers: "frame_bounds", first: true) }
        }
    }

    func testStructMembersAfterDotAndArrow() throws {
        try MainActor.assumeIsolated {
            var h = try expect("state->", offers: "hour_value")
            XCTAssertEqual(Set(h.names), ["hour_value", "face_color"])
            h = try expect("state->h", offers: "hour_value", first: true)
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "  state->hour_value")
            h = try expect("s_state.", offers: "face_color")
            h = try expect("s_state.f", offers: "face_color", first: true)
            h.type("<Tab>")
            XCTAssertEqual(h.currentLine.text, "  s_state.face_color")
            try expect("frame_bounds.", offers: "size")
            try expect("frame_bounds.si", offers: "size", first: true)
            h = try expect("frame_bounds.size.", offers: "w")
            XCTAssertEqual(Set(h.names), ["w", "h"])
        }
    }

    func testDotOnAPointerBecomesArrow() throws {
        try MainActor.assumeIsolated {
            let h = try expect("state.h", offers: "hour_value", first: true)
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "  state->hour_value")
        }
    }

    func testSDKFunctionsTypesMacrosAndEnums() throws {
        try MainActor.assumeIsolated {
            var h = try expect("text_layer_cr", offers: "text_layer_create", first: true)
            XCTAssertEqual(h.items.first?.kind, .function)
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "  text_layer_create()")
            XCTAssertEqual(h.currentLine.column, 20, "caret between the parentheses")

            h = try expect("window_cre", offers: "window_create", first: true)
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "  window_create()")
            XCTAssertEqual(h.currentLine.column, 17, "no parameters: caret after the parentheses")

            h = try expect("GColorRe", offers: "GColorRed", first: true)
            XCTAssertEqual(h.items.first?.kind, .macro)
            h = try expect("APP_LO", offers: "APP_LOG", first: true)
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "  APP_LOG()", "a function-like macro gets parentheses")
            h = try expect("BUTTON_ID_SE", offers: "BUTTON_ID_SELECT", first: true)
            XCTAssertEqual(h.items.first?.kind, .enumMember)
            h = try expect("TextL", offers: "TextLayer", first: true)
            XCTAssertEqual(h.items.first?.kind, .type)
            XCTAssertEqual(h.names.filter { $0 == "TextLayer" }.count, 1, "the typedef and its struct tag are one row")
        }
    }

    func testIdentifierDeclaredInTheUnsavedBuffer() throws {
        try MainActor.assumeIsolated {
            let f = try ClangdFixture.get()
            let h = f.harness
            h.load(ClangdFixture.text())
            h.type("int fresh_total = 1;<CR>fre")
            XCTAssertTrue(h.waitForItem("fresh_total"), "\(h.names.prefix(10))")
            XCTAssertEqual(h.names.first, "fresh_total")
            XCTAssertTrue(f.doc.isDirty, "never saved")
        }
    }

    func testDeletingWidensTheList() throws {
        try MainActor.assumeIsolated {
            let h = try expect("minu", offers: "minutes_elapsed", first: true)
            let narrow = h.names.count
            h.type("<BS><BS><BS>")
            XCTAssertTrue(h.wait { h.names.count > narrow }, "after deleting back to \"m\" the list should be asked for again: \(h.names.prefix(10))")
            h.spin(0.25)
            XCTAssertEqual(h.names.first, "minutes_elapsed")
            h.type("<BS>")
            h.spin(0.25)
            XCTAssertFalse(h.popupVisible, "nothing left to complete")
        }
    }

    func testMidWordReplacesTheWholeName() throws {
        try MainActor.assumeIsolated {
            let h = try expect("c", offers: "local_counter", body: "  lo|_counter", first: true)
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "  local_counter")
            XCTAssertEqual(h.currentLine.column, 15)
        }
    }

    func testFileScopeVersusFunctionBody() throws {
        try MainActor.assumeIsolated {
            try expect("static TextL", offers: "TextLayer", body: "", fileScope: "|")
            let h = try expect("int x = loc", offers: "localtime", body: "", fileScope: "|")
            XCTAssertFalse(h.names.contains("local_counter"), "a local isn't in scope at file scope: \(h.names.prefix(10))")
            try expect("int x = s_ti", offers: "s_tick_count", body: "", fileScope: "|", first: true)
            try expect("loc", offers: "local_counter", first: true)
        }
    }

    func testPositionsAreUTF16() throws {
        try MainActor.assumeIsolated {
            let h = try expect("loc", offers: "local_counter", body: "  /* ünï 🙂 */ |", first: true)
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "  /* ünï 🙂 */ local_counter")
        }
    }

    func testVimInsertModeKeys() throws {
        try MainActor.assumeIsolated {
            TestDefaults.set(["vimMode": true])
            let h = try ClangdFixture.get().harness
            h.load(ClangdFixture.text(body: "  x|"))
            h.type("A<BS>loc")
            XCTAssertEqual(h.tv.vim.mode, .insert)
            XCTAssertTrue(h.waitForItem("local_counter"), "\(h.names.prefix(10))")
            XCTAssertGreaterThan(h.items.count, 1)
            h.type("<C-n>")
            XCTAssertEqual(h.tv.completion.selectedIndex, 1)
            h.type("<C-p>")
            XCTAssertEqual(h.tv.completion.selectedIndex, 0)
            h.type("<Down><Up><CR>")
            XCTAssertEqual(h.currentLine.text, "  local_counter")
            XCTAssertEqual(h.tv.vim.mode, .insert, "accepting stays in insert mode")
            h.type(" = s_ti")
            XCTAssertTrue(h.waitForItem("s_tick_count"))
            h.type("<Esc>")
            XCTAssertFalse(h.popupVisible)
            XCTAssertEqual(h.tv.vim.mode, .normal, "Esc closes the list and leaves insert mode, as in Vim")
            XCTAssertEqual(h.currentLine.text, "  local_counter = s_ti")
        }
    }

    // MARK: Server plumbing

    func testServerRestartsAfterACrash() throws {
        try MainActor.assumeIsolated {
            let f = try ClangdFixture.get()
            try expect("loc", offers: "local_counter", first: true)
            guard let pid = f.workspace.clangd.serverProcessIdentifier else { return XCTFail("clangd isn't running") }
            // Only this test's own clangd (a child of the test process).
            XCTAssertEqual(kill(pid, SIGKILL), 0)
            XCTAssertTrue(f.harness.wait(30) {
                f.workspace.clangd.serverProcessIdentifier.map { $0 != pid } ?? false
            }, "clangd wasn't restarted")
            // The restarted clangd has the open file back, unsaved edits included.
            let h = f.harness
            h.load(ClangdFixture.text())
            h.type("int after_crash = 2;<CR>after")
            XCTAssertTrue(h.waitForItem("after_crash", timeout: 30), "\(h.names.prefix(10))")
            try expect("s_ti", offers: "s_tick_count", first: true)
        }
    }

    func testCompletionInAFileClangdHasNotBeenToldAbout() throws {
        try MainActor.assumeIsolated {
            let f = try ClangdFixture.get()
            let url = f.root.appendingPathComponent("src/c/never_opened.c")
            let text = "#include <pebble.h>\nstatic void f(void) {\n  int unseen_value = 1;\n  unse\n}\n"
            let items = runAsync { await f.workspace.clangd.completions(url, text: text, line: 3, character: 6) } ?? []
            XCTAssertEqual(items.first?.filterText, "unseen_value", "\(items.prefix(5).map(\.filterText))")
            // Text clangd wasn't sent a change for is sent before completing.
            let edited = text.replacingOccurrences(of: "unseen_value", with: "renamed_value").replacingOccurrences(of: "  unse", with: "  rena")
            let again = runAsync { await f.workspace.clangd.completions(url, text: edited, line: 3, character: 6) } ?? []
            let names = again.map(\.filterText)
            XCTAssertTrue(names.contains("renamed_value"), "\(names.prefix(5))")
            XCTAssertFalse(names.contains("unseen_value"), "completed against the old text: \(names.prefix(5))")
        }
    }

    func testCancelledRequestAnswersAtOnceAndTheNextOneWorks() throws {
        try MainActor.assumeIsolated {
            let f = try ClangdFixture.get()
            let h = f.harness
            h.load(ClangdFixture.text(body: "  loc|"))
            let line = h.tv.currentLine - 1
            var finished = false
            let task = Task { @MainActor in
                _ = await f.workspace.clangd.completions(f.doc.url, text: h.text, line: line, character: 5)
                finished = true
            }
            task.cancel()
            XCTAssertTrue(h.wait(2) { finished })
            let items = runAsync { await f.workspace.clangd.completions(f.doc.url, text: h.text, line: line, character: 5) } ?? []
            XCTAssertEqual(items.first?.filterText, "local_counter")
        }
    }

    // MARK: JavaScript

    @MainActor
    private func js(_ marked: String) throws -> EditorHarness {
        let h = try ClangdFixture.get().jsHarness
        h.load(marked)
        return h
    }

    func testJavaScriptWords() throws {
        try MainActor.assumeIsolated {
            var h = try js("var temperature = 0;\nvar id = 1;\n|")
            h.type("tem")
            XCTAssertTrue(h.waitForItem("temperature"), "\(h.names)")
            XCTAssertEqual(h.names.first, "temperature")
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "temperature")

            h = try js("var temperature = 0;\nvar id = 1;\n|")
            h.type("i")
            XCTAssertTrue(h.waitForItem("id"), "a two-letter variable after one letter: \(h.names)")

            h = try js("var temperature = 0;\n|")
            h.type("formatR")
            XCTAssertTrue(h.waitForItem("formatReading"), "a word from another open file: \(h.names)")

            h = try js("|")
            h.type("render.dr")
            XCTAssertTrue(h.waitForItem("drawText"), "\(h.names)")
            h.type("<CR>")
            XCTAssertEqual(h.currentLine.text, "render.drawText()")
            XCTAssertEqual(h.currentLine.column, 16)
        }
    }
}

// MARK: - Triggering, races and keys

/// A host that answers completion requests from a script, after a chosen delay.
@MainActor
final class ScriptedHost: CodeTextViewHost {
    var requests: [String] = []
    /// Names offered: those that start with the request's name (what a server would send).
    var names = ["alpha", "alphabet", "alpine", "beta", "gamma_ray", "width", "make_thing", "reset_all"]
    var delay: (String) -> TimeInterval = { _ in 0 }

    func textView(_ view: CodeTextView, completionsFor prefix: String, line: Int, character: Int) async -> [CompletionItem] {
        requests.append(prefix)
        // Not cancellable, like a server's reply: a late answer really does arrive late.
        let d = delay(prefix)
        if d > 0 { await withCheckedContinuation { c in DispatchQueue.main.asyncAfter(deadline: .now() + d) { c.resume() } } }
        let typed = String(prefix.split(separator: ".", omittingEmptySubsequences: false).last ?? "")
        return names.filter { typed.isEmpty || $0.hasPrefix(typed) }.map { name in
            switch name {
            case "make_thing": CompletionItem(label: "make_thing(int size)", insertText: name, detail: prefix, kind: .function)
            case "reset_all": CompletionItem(label: "reset_all()", insertText: name, detail: prefix, kind: .function)
            default: CompletionItem(label: name, insertText: name, detail: prefix, kind: .variable)
            }
        }
    }

    func textViewDidChange(_ view: CodeTextView) {}
    func textView(_ view: CodeTextView, toggleBreakpointAt line: Int) {}
    func textViewSave(_ view: CodeTextView) {}
    func textViewJumpToDefinition(_ view: CodeTextView, line: Int, character: Int) {}
    func textView(_ view: CodeTextView, evaluate expression: String) async -> String? { nil }
    func textViewVimStatusChanged(_ view: CodeTextView) {}
    func textView(_ view: CodeTextView, quickHelpFor word: String, at rect: NSRect) {}
    func textView(_ view: CodeTextView, signatureHelpAt line: Int, character: Int) async -> SignatureHelp? { nil }
    func textView(_ view: CodeTextView, hoverFor word: String, line: Int, character: Int) async -> HoverInfo? { nil }
    func textView(_ view: CodeTextView, linesMovedFrom line: Int, delta: Int) {}
}

/// IntelliJ-style parameter hints from the real clangd and the offline docs.
final class SignatureHelpTests: XCTestCase {
    override func setUp() { TestDefaults.set(["vimMode": false]) }
    override func tearDown() { TestDefaults.reset() }

    @MainActor
    func testHintFollowsArguments() throws {
        let h = try ClangdFixture.get().harness
        h.load(ClangdFixture.text(body: "  text_layer_set_text|"))
        h.type("(")
        XCTAssertTrue(h.wait { h.tv.signatureHelp.help != nil }, "no hint after (")
        let sig = try XCTUnwrap(h.tv.signatureHelp.help?.current)
        XCTAssertEqual(sig.name, "text_layer_set_text")
        XCTAssertEqual(sig.parameters.count, 2, sig.label)
        XCTAssertEqual(sig.parameterText(0).map(SignatureHelpView.parameterName), "text_layer")
        XCTAssertEqual(h.tv.signatureHelp.help?.activeParameter, 0)
        h.type("s_text_layer, ")
        XCTAssertTrue(h.wait { h.tv.signatureHelp.help?.activeParameter == 1 }, "second argument not highlighted")
        XCTAssertEqual(sig.parameterText(1).map(SignatureHelpView.parameterName), "text")
        // a nested call gets its own hint, and the outer one comes back after it
        h.type("strlen(")
        XCTAssertTrue(h.wait { h.tv.signatureHelp.help?.current?.name == "strlen" }, "nested call hint")
        h.type("\"a\")")
        XCTAssertTrue(h.wait { h.tv.signatureHelp.help?.current?.name == "text_layer_set_text" }, "outer hint back")
        h.type(");")
        XCTAssertTrue(h.wait { h.tv.signatureHelp.help == nil }, "hint stays after the call is closed")
    }

    @MainActor
    func testAcceptingAFunctionOpensItsHint() throws {
        let h = try ClangdFixture.get().harness
        h.load(ClangdFixture.text(body: "  layer_mark_di|"))
        h.type("r")
        XCTAssertTrue(h.waitForItem("layer_mark_dirty"))
        h.type("<Tab>")
        XCTAssertTrue(h.wait { h.tv.signatureHelp.help?.current?.name == "layer_mark_dirty" }, "no hint after accepting")
    }

    @MainActor
    func testDocsGiveEachParameterItsDescription() throws {
        let store = DocsStore.shared
        store.loadIfAvailable()
        let start = Date()
        while store.state != .ready, Date().timeIntervalSince(start) < 15 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        try XCTSkipUnless(store.state == .ready, "offline docs not downloaded on this machine")
        let doc = try XCTUnwrap(store.doc(for: "text_layer_set_text"))
        XCTAssertEqual(doc.parameters.map(\.name), ["text_layer", "text"])
        XCTAssertTrue(doc.parameterText(named: "text")?.contains("null-terminated") == true, "\(doc.parameters)")
        XCTAssertTrue(doc.summary.hasPrefix("Sets the pointer"), doc.summary)
        XCTAssertTrue(doc.note.contains("not copied"), doc.note)
        let fill = try XCTUnwrap(store.doc(for: "graphics_fill_rect"))
        XCTAssertEqual(fill.parameters.map(\.name), ["ctx", "rect", "corner_radius", "corner_mask"])
        XCTAssertTrue(fill.signature.contains("GContext"), fill.signature)

        // Coverage over the whole C API: functions with arguments whose parameters all got described.
        var withArgs = 0, complete = 0, misses: [String] = []
        for sym in store.symbols where sym.kind == "function" && sym.signature.contains("(") && !sym.signature.contains("(void)") && !sym.signature.hasSuffix("()") {
            guard let d = store.doc(for: sym.name) else { continue }
            withArgs += 1
            let expected = sym.signature.split(separator: "(", maxSplits: 1).last.map { $0.split(separator: ",").count } ?? 0
            if d.parameters.isEmpty { withArgs -= 1; continue }   // the docs don't describe them
            if d.parameters.count == expected, d.parameters.allSatisfy({ !$0.text.isEmpty }) { complete += 1 }
            else if misses.count < 25 { misses.append("\(sym.name): \(d.parameters.map(\.name)) vs \(expected)") }
        }
        let report = "DOC PARAMS: \(complete)/\(withArgs) complete\n" + misses.joined(separator: "\n")
        try? report.write(toFile: NSTemporaryDirectory() + "doc-coverage.txt", atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(Double(complete) / Double(max(1, withArgs)), 0.97, report)
        let std = try XCTUnwrap(store.doc(for: "grect_standardize"))
        XCTAssertEqual(std.parameters.map(\.name), ["rect"])
        XCTAssertTrue(std.parameters[0].text.contains("In:") && std.parameters[0].text.contains("Out:"), std.parameters[0].text)
    }
}

final class CompletionBehaviourTests: XCTestCase {
    override func setUp() { TestDefaults.set(["vimMode": false]) }
    override func tearDown() { TestDefaults.reset() }

    @MainActor
    private func harness(_ marked: String = "|", host: ScriptedHost) -> EditorHarness {
        let h = EditorHarness(text: "")
        h.tv.host = host
        h.load(marked)
        return h
    }

    /// The rows' answers came from the request for `prefix`.
    @MainActor
    private func shownFrom(_ h: EditorHarness, _ prefix: String) -> Bool {
        h.popupVisible && !h.items.isEmpty && h.items.allSatisfy { $0.detail == prefix }
    }

    func testOneLetterAsksAndDigitsDont() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness(host: host)
            h.type("a")
            XCTAssertTrue(h.waitForItem("alpha"))
            XCTAssertEqual(host.requests, ["a"])
            h.type(" 12")
            h.spin(0.2)
            XCTAssertEqual(host.requests, ["a"], "nothing asked inside a number")
            XCTAssertFalse(h.popupVisible)
        }
    }

    func testSettingOffStillAllowsAskingByHand() {
        MainActor.assumeIsolated {
            TestDefaults.set(["vimMode": false, "autocomplete": false])
            let host = ScriptedHost()
            let h = harness(host: host)
            h.type("al")
            h.spin(0.2)
            XCTAssertTrue(host.requests.isEmpty)
            h.type("x.")
            h.spin(0.2)
            XCTAssertTrue(host.requests.isEmpty, "\".\" respects the setting too")
            h.type("<BS><BS><C-Space>")
            XCTAssertTrue(h.waitForItem("alpha"))
        }
    }

    func testAReplyForAnOlderPrefixIsDropped() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            host.delay = { $0 == "al" ? 0.4 : 0.02 }
            let h = harness(host: host)
            h.type("al")
            h.spin(0.15)   // "al" is being answered
            h.type("p")
            XCTAssertTrue(h.wait { self.shownFrom(h, "alp") })
            h.spin(0.6)    // the slow "al" reply has come and gone
            XCTAssertTrue(shownFrom(h, "alp"), "\(h.items.map(\.detail))")
            XCTAssertEqual(host.requests, ["al", "alp"])
        }
    }

    func testAReplyAfterTheCaretMovedIsDropped() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            host.delay = { _ in 0.25 }
            let h = harness(host: host)
            h.type("al<Left>")
            h.spin(0.5)
            XCTAssertEqual(host.requests, ["al"])
            XCTAssertFalse(h.popupVisible)
        }
    }

    func testAReplyAfterTheTextChangedIsDropped() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            host.delay = { _ in 0.25 }
            let h = harness(host: host)
            h.type("al")
            h.spin(0.1)
            // Same caret position, different text (as an edit elsewhere or an undo might leave it).
            h.tv.replace(NSRange(location: 0, length: 2), with: "be")
            h.tv.setSelectedRange(NSRange(location: 2, length: 0))
            h.spin(0.4)
            XCTAssertFalse(h.popupVisible, "\(h.names)")
        }
    }

    func testTypingASpaceOrLosingFocusDropsTheReply() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            host.delay = { _ in 0.25 }
            var h = harness(host: host)
            h.type("al ")
            h.spin(0.5)
            XCTAssertFalse(h.popupVisible)

            h = harness(host: host)
            h.type("al")
            h.window.makeFirstResponder(nil)
            h.spin(0.5)
            XCTAssertFalse(h.popupVisible)
        }
    }

    func testEscapeWhileAReplyIsComingKeepsTheListClosed() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness(host: host)
            h.type("al")
            XCTAssertTrue(h.waitForItem("alpha"))
            host.delay = { _ in 0.25 }
            h.type("p<Esc>")
            XCTAssertFalse(h.popupVisible)
            h.spin(0.5)
            XCTAssertFalse(h.popupVisible, "the reply for \"alp\" reopened the list")
            XCTAssertEqual(h.text, "alp")
        }
    }

    func testMemberAccessStaysOpenWhileTypingTheMember() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness("s|", host: host)
            h.type(".")
            XCTAssertTrue(h.waitForItem("width"))
            XCTAssertEqual(h.items.count, host.names.count)
            h.type("w")
            XCTAssertTrue(h.popupVisible, "the first letter after \".\" closed the list")
            XCTAssertTrue(h.wait { self.shownFrom(h, "w") })
            XCTAssertEqual(h.names, ["width"])
            h.type("<BS>")
            XCTAssertTrue(h.wait { self.shownFrom(h, "") }, "deleting back to the \".\" lists every member again")
            h.type("<BS>")
            h.spin(0.2)
            XCTAssertFalse(h.popupVisible, "the \".\" is gone")
            h.type("->")
            XCTAssertTrue(h.waitForItem("width"))
        }
    }

    func testDeletingAsksAgainAndDeletingEverythingCloses() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness(host: host)
            h.type("alph")
            XCTAssertTrue(h.wait { self.shownFrom(h, "alph") })
            XCTAssertEqual(h.names, ["alpha", "alphabet"])
            h.type("<BS><BS>")
            XCTAssertTrue(h.wait { self.shownFrom(h, "al") })
            XCTAssertEqual(h.names, ["alpha", "alphabet", "alpine"], "the shorter prefix matches more")
            h.type("<BS><BS>")
            h.spin(0.2)
            XCTAssertFalse(h.popupVisible)
        }
    }

    func testCaretLeavingTheNameCloses() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness("x |", host: host)
            h.type("al")
            XCTAssertTrue(h.waitForItem("alpha"))
            h.type("<Left>")
            XCTAssertTrue(h.popupVisible, "still inside the name")
            XCTAssertEqual(h.names, ["alpha", "alphabet", "alpine"])
            h.type("<Left>")
            XCTAssertFalse(h.popupVisible, "at the start of the name")
            h.type("<Right><Right>")
            XCTAssertFalse(h.popupVisible, "moving back doesn't reopen it")
        }
    }

    func testArrowsControlKeysReturnAndTab() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness(host: host)
            h.type("al")
            XCTAssertTrue(h.waitForItem("alpine"))
            XCTAssertEqual(h.names, ["alpha", "alphabet", "alpine"])
            XCTAssertEqual(h.tv.completion.selectedIndex, 0)
            h.type("<Down><Down><Down>")
            XCTAssertEqual(h.tv.completion.selectedIndex, 2, "stops at the last row")
            h.type("<Up>")
            XCTAssertEqual(h.tv.completion.selectedIndex, 1)
            h.type("<C-p><C-p>")
            XCTAssertEqual(h.tv.completion.selectedIndex, 0, "stops at the first row")
            h.type("<C-n>")
            XCTAssertEqual(h.tv.completion.selectedIndex, 1)
            XCTAssertEqual(h.text, "al", "moving through the list doesn't edit")
            h.type("<Tab>")
            XCTAssertEqual(h.text, "alphabet")
            XCTAssertFalse(h.popupVisible)

            h.load("|")
            h.type("alp")
            XCTAssertTrue(h.wait { self.shownFrom(h, "alp") })
            h.type("<Down><CR>")
            XCTAssertEqual(h.text, "alphabet")
            h.type("<CR>")
            XCTAssertEqual(h.text, "alphabet\n", "Return after accepting is a new line")
        }
    }

    func testSelectionSurvivesAFreshReplyForTheSamePrefix() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness(host: host)
            h.type("al")
            XCTAssertTrue(h.waitForItem("alpine"))
            h.type("<Down><Down>")
            let asked = host.requests.count
            h.type("<C-Space>")
            XCTAssertTrue(h.wait { host.requests.count > asked })
            h.spin(0.15)
            XCTAssertEqual(h.tv.completion.selectedIndex, 2)
            XCTAssertEqual(h.items[h.tv.completion.selectedIndex].filterText, "alpine")
        }
    }

    func testReturnAfterAFullyTypedNameIsANewLine() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness(host: host)
            h.type("alpha")
            XCTAssertTrue(h.wait { self.shownFrom(h, "alpha") })
            XCTAssertEqual(h.names, ["alpha", "alphabet"])
            h.type("<CR>")
            XCTAssertEqual(h.text, "alpha\n")
            XCTAssertFalse(h.popupVisible)
        }
    }

    func testEscapeClosesWithoutEditing() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness(host: host)
            h.type("al")
            XCTAssertTrue(h.waitForItem("alpha"))
            h.type("<Esc>")
            XCTAssertFalse(h.popupVisible)
            XCTAssertEqual(h.text, "al")
            h.type("<Down>")
            XCTAssertEqual(h.text, "al", "keys go to the text again")
        }
    }

    func testAcceptReplacesTheWholeNameAndAddsParentheses() {
        MainActor.assumeIsolated {
            let host = ScriptedHost()
            let h = harness("x = al|zzz;", host: host)
            h.type("p")
            XCTAssertTrue(h.wait { self.shownFrom(h, "alp") })
            h.type("<CR>")
            XCTAssertEqual(h.text, "x = alpha;", "mid-word: the rest of the name is replaced")

            h.load("ma|")
            h.type("k")
            XCTAssertTrue(h.waitForItem("make_thing"))
            h.type("<CR>")
            XCTAssertEqual(h.text, "make_thing()")
            XCTAssertEqual(h.caret, 11, "between the parentheses")

            h.load("re|")
            h.type("s")
            XCTAssertTrue(h.waitForItem("reset_all"))
            h.type("<CR>")
            XCTAssertEqual(h.text, "reset_all()")
            XCTAssertEqual(h.caret, 11, "nothing to pass: after the parentheses")

            h.load("ma|(1)")
            h.type("k")
            XCTAssertTrue(h.waitForItem("make_thing"))
            h.type("<CR>")
            XCTAssertEqual(h.text, "make_thing(1)", "no second pair")
        }
    }

    func testAcceptHonoursAnEditThatStartsBeforeTheName() {
        MainActor.assumeIsolated {
            let h = EditorHarness(text: "p.ho|")
            h.tv.host = ScriptedHost()
            let item = CompletionItem(label: "hour", insertText: "->hour", filterText: "hour", detail: "int", kind: .field,
                                      editStart: .init(line: 0, character: 1))
            h.tv.acceptCompletion(item)
            XCTAssertEqual(h.text, "p->hour")
            XCTAssertEqual(h.caret, 7)
        }
    }

    // MARK: Vim

    func testVimEscapeClosesTheListAndLeavesInsertMode() {
        MainActor.assumeIsolated {
            TestDefaults.set(["vimMode": true])
            let host = ScriptedHost()
            let h = harness("x |", host: host)
            h.type("Aal")
            XCTAssertTrue(h.waitForItem("alpha"))
            h.type("<Esc>")
            XCTAssertFalse(h.popupVisible)
            XCTAssertEqual(h.tv.vim.mode, .normal)
            XCTAssertEqual(h.text, "x al")

            h.type("Ap")
            XCTAssertTrue(h.waitForItem("alpha"))
            h.type("<C-[>")
            XCTAssertFalse(h.popupVisible, "CTRL-[ is Escape")
            XCTAssertEqual(h.tv.vim.mode, .normal)
            h.type("j<CR><Down>")
            XCTAssertEqual(h.text, "x alp", "normal-mode keys don't reach a closed list")
        }
    }

    func testVimEscapeWhileAReplyIsComing() {
        MainActor.assumeIsolated {
            TestDefaults.set(["vimMode": true])
            let host = ScriptedHost()
            host.delay = { _ in 0.25 }
            let h = harness("x |", host: host)
            h.type("Aal<Esc>")
            h.spin(0.5)
            XCTAssertFalse(h.popupVisible, "no list in normal mode")
            XCTAssertEqual(h.tv.vim.mode, .normal)
        }
    }

    func testVimControlNAndPOpenTheListInInsertMode() {
        MainActor.assumeIsolated {
            TestDefaults.set(["vimMode": true])
            let host = ScriptedHost()
            let h = harness("x al|", host: host)
            h.type("A<C-n>")
            XCTAssertTrue(h.waitForItem("alpine"), "CTRL-N opens the list, as in Vim")
            h.type("<C-n><C-n>")
            XCTAssertEqual(h.tv.completion.selectedIndex, 2)
            h.type("<C-p><CR>")
            XCTAssertEqual(h.text, "x alphabet")
            XCTAssertEqual(h.tv.vim.mode, .insert)
            h.type("<Esc>")
            let before = h.text
            h.type("<C-n>")
            XCTAssertEqual(h.text, before)
            XCTAssertFalse(h.popupVisible, "in normal mode CTRL-N is a motion")
        }
    }

    // MARK: LSP client

    func testLSPClientCancelAndExitAnswerOutstandingRequests() throws {
        try MainActor.assumeIsolated {
            // A "server" that never answers.
            let client = LSPClient(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"],
                                   cwd: FileManager.default.temporaryDirectory)
            try client.start()
            let h = EditorHarness(text: "")
            var exited = false
            client.onExit = { exited = true }

            var first: Any?? = .none
            let task = Task { @MainActor in first = await client.request("textDocument/completion", [:]) }
            h.spin(0.1)
            XCTAssertNil(first as Any?, "still waiting")
            task.cancel()
            XCTAssertTrue(h.wait(2) { first != nil }, "cancelling answers at once")
            XCTAssertNil(first!)

            var second: Any?? = .none
            Task { @MainActor in second = await client.request("textDocument/completion", [:]) }
            h.spin(0.1)
            kill(client.processIdentifier, SIGKILL)
            XCTAssertTrue(h.wait(5) { second != nil && exited }, "the server's exit answers what's outstanding")
        }
    }
}
