import AppKit
@testable import Dot
import SwiftUI
import XCTest

/// The standard text-editing shortcuts reach Dot's text fields through the Edit menu.
///
/// Every window here is a nonactivating panel placed off every display, so it
/// can take the keyboard without activating the test process or appearing on
/// screen. The field editor records a paste instead of reading the pasteboard,
/// and History copies into a list, so no test touches the clipboard.
@MainActor
final class EditMenuTests: XCTestCase {
    private var savedMenu: NSMenu?
    private var panels: [KeyPanel] = []

    override func setUp() async throws {
        savedMenu = NSApplication.shared.mainMenu
    }

    override func tearDown() async throws {
        for panel in panels { panel.orderOut(nil); panel.close() }
        panels = []
        NSApp.mainMenu = savedMenu
    }

    /// Every standard editing shortcut names its action and goes to the first responder.
    func testTheEditMenuCarriesTheStandardTextShortcuts() {
        let items = EditMenu.makeMainMenu().items.compactMap(\.submenu).flatMap(\.items)
        let expected: [(key: String, modifiers: NSEvent.ModifierFlags, action: Selector)] = [
            ("x", .command, #selector(NSText.cut(_:))),
            ("c", .command, #selector(NSText.copy(_:))),
            ("v", .command, #selector(NSText.paste(_:))),
            ("a", .command, #selector(NSText.selectAll(_:))),
            ("z", .command, NSSelectorFromString("undo:")),
            ("z", [.command, .shift], NSSelectorFromString("redo:")),
        ]
        for shortcut in expected {
            let item = items.first {
                $0.keyEquivalent == shortcut.key && $0.keyEquivalentModifierMask == shortcut.modifiers
            }
            XCTAssertEqual(item?.action, shortcut.action, "no item for \(shortcut.modifiers) \(shortcut.key)")
            XCTAssertNil(item?.target, "\(shortcut.key) must go to the field being edited")
        }
        XCTAssertNil(
            items.first { $0.keyEquivalent == "q" || $0.keyEquivalent == "w" },
            "the menu must not add a way to quit Dot or close its windows by accident"
        )
    }

    /// Command-V pastes into a focused field only once the Edit menu is installed.
    ///
    /// Without the menu the same event reaches nothing, which is the defect: a
    /// key could be typed into the API key field but not pasted.
    func testCommandVReachesTheFocusedFieldOnlyThroughTheEditMenu() throws {
        let (panel, editor) = focusedField()

        NSApp.mainMenu = nil
        NSApp.sendEvent(try commandKey("v", in: panel))
        XCTAssertEqual(editor.pastes, 0, "without an Edit menu Command-V should reach nothing")

        NSApp.mainMenu = EditMenu.makeMainMenu()
        NSApp.sendEvent(try commandKey("v", in: panel))
        XCTAssertEqual(editor.pastes, 1, "Command-V did not paste into the focused field")
    }

    /// A view that handles a Command shortcut itself still receives it first.
    ///
    /// The shortcut recorder takes every Command combination the user presses;
    /// the Edit menu must not take Command-V or Command-Z away from it.
    func testAViewThatHandlesACommandShortcutItselfStillReceivesIt() throws {
        let (panel, editor) = focusedField()
        let capture = CapturingView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        panel.contentView?.addSubview(capture)
        XCTAssertTrue(panel.makeFirstResponder(capture))
        NSApp.mainMenu = EditMenu.makeMainMenu()

        NSApp.sendEvent(try commandKey("v", in: panel))
        NSApp.sendEvent(try commandKey("z", in: panel))

        XCTAssertEqual(capture.captured, ["v", "z"], "the menu took a shortcut the view handles")
        XCTAssertEqual(capture.menuActions, [], "the menu acted before the view could take the shortcut")
        XCTAssertEqual(editor.pastes, 0)
    }

    /// Command-C in the History list still copies the selected transcript.
    ///
    /// The Edit menu is offered Command-C before the list's own key handling,
    /// and a Copy item that nothing answers still swallows the shortcut, so the
    /// list has to answer Copy itself.
    func testCommandCInTheHistoryListStillCopiesTheSelectedTranscript() throws {
        FontFixture.register()
        let entries = (0..<4).map { "History transcript \($0)" }
        let copied = CopyLog()
        let size = CGSize(width: 620, height: 560)
        let host = NSHostingView(rootView: AnyView(
            HistoryView(
                history: entries,
                onCopy: { copied.texts.append($0) },
                onClear: {},
                onClose: {}
            )
            .environment(\.historyHeadless, true)
        ))
        host.frame = NSRect(origin: .zero, size: size)
        let panel = keyPanel(size: size)
        panel.contentView = host
        host.layoutSubtreeIfNeeded()
        CATransaction.flush()
        let table = try XCTUnwrap(
            allViews(in: host).first { $0 is HistoryTranscriptTableView } as? HistoryTranscriptTableView,
            "the History list has no table"
        )
        XCTAssertTrue(panel.makeFirstResponder(table))
        table.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
        XCTAssertEqual(table.selectedRow, 2)
        NSApp.mainMenu = EditMenu.makeMainMenu()

        NSApp.sendEvent(try commandKey("c", in: panel))

        XCTAssertEqual(copied.texts, [entries[2]], "Command-C did not copy the selected transcript")
    }

    /// An off-screen panel that has the keyboard, the way a Settings window has it.
    private func keyPanel(size: CGSize, editor: RecordingFieldEditor? = nil) -> KeyPanel {
        let panel = KeyPanel(size: size, editor: editor)
        panels.append(panel)
        panel.orderFrontRegardless()
        panel.makeKey()
        XCTAssertTrue(panel.isKeyWindow, "the fixture could not make the panel key")
        return panel
    }

    /// A key panel whose text field is being edited with a recording field editor.
    private func focusedField() -> (KeyPanel, RecordingFieldEditor) {
        let editor = RecordingFieldEditor()
        editor.isFieldEditor = true
        let panel = keyPanel(size: CGSize(width: 320, height: 80), editor: editor)
        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 280, height: 24))
        panel.contentView?.addSubview(field)
        XCTAssertTrue(panel.makeFirstResponder(field))
        XCTAssertTrue(panel.firstResponder === editor, "the field is not being edited")
        return (panel, editor)
    }

    private func commandKey(_ key: String, in window: NSWindow) throws -> NSEvent {
        let keyCodes: [String: UInt16] = ["a": 0, "x": 7, "c": 8, "v": 9, "z": 6]
        return try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: key,
            charactersIgnoringModifiers: key,
            isARepeat: false,
            keyCode: try XCTUnwrap(keyCodes[key])
        ))
    }

    private func allViews(in view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { allViews(in: $0) }
    }
}

/// The transcripts History handed to its copy action.
private final class CopyLog {
    var texts: [String] = []
}

/// A field editor that counts pastes instead of reading the pasteboard.
private final class RecordingFieldEditor: NSTextView {
    var pastes = 0

    override func paste(_ sender: Any?) {
        pastes += 1
    }
}

/// A nonactivating panel off every display that can take the keyboard.
///
/// A nonactivating panel becomes key without activating its app, which is how
/// the island takes the keyboard for inline edits; a test can therefore give
/// it the keyboard without taking focus from whatever the person is using.
private final class KeyPanel: NSPanel {
    private let editor: RecordingFieldEditor?

    init(size: CGSize, editor: RecordingFieldEditor?) {
        self.editor = editor
        super.init(
            contentRect: NSRect(origin: OffscreenWindow.origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        setFrameOrigin(OffscreenWindow.origin)
    }

    override var canBecomeKey: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? {
        editor ?? super.fieldEditor(createFlag, for: object)
    }
}

/// A view that takes every Command combination, as the shortcut recorder does.
///
/// It also answers Paste and Undo, so the Edit menu's items are enabled while
/// it has the keyboard: if the menu were offered the shortcut first, it would
/// act, and the test would see it.
private final class CapturingView: NSView {
    var captured: [String] = []
    var menuActions: [String] = []

    override var acceptsFirstResponder: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        captured.append(event.charactersIgnoringModifiers ?? "")
        return true
    }

    @objc func paste(_ sender: Any?) {
        menuActions.append("paste")
    }

    @objc func undo(_ sender: Any?) {
        menuActions.append("undo")
    }
}
