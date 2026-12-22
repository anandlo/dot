import AppKit
import DotCore
import SwiftUI
import XCTest
@testable import Dot

/// Where the cursor goes when a Dot window is pressed outside the text being
/// edited, for the fields that are not a row of Settings.
@MainActor
final class DotWindowEditingTests: XCTestCase {
    nonisolated override func setUp() {
        super.setUp()
        MainActor.assumeIsolated {
            _ = NSApplication.shared
            XCTAssertTrue(FontFixture.register())
        }
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
        guard let view else { return [] }
        return ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func press(_ window: NSWindow, at point: NSPoint) throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ))
        }
        // A text view tracks the press and takes the release from the queue.
        NSApplication.shared.postEvent(try event(.leftMouseUp), atStart: false)
        window.sendEvent(try event(.leftMouseDown))
        if let up = NSApplication.shared.nextEvent(
            matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true
        ) {
            window.sendEvent(up)
        }
        pump(0.2)
    }

    private func centre(_ view: NSView) -> NSPoint {
        view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    private struct EditorPage: View {
        @State private var text = "One line"

        var body: some View {
            VStack {
                DotTextEditor(text: $text, height: 90, accessibilityLabel: "Prompt")
                    .frame(width: 300)
                Spacer()
            }
            .padding(20)
            .frame(width: 400, height: 300)
        }
    }

    func testAPressBesideTheMultilineEditorEndsTheEditing() throws {
        let host = DotWindowHost(title: "Editor", size: CGSize(width: 400, height: 300), offscreen: true)
        defer { host.dismiss(animated: false) }
        host.present { EditorPage() }
        pump(0.2)
        let window = try XCTUnwrap(host.window)
        let scrollView = try XCTUnwrap(DotTextEditor.scrollView(in: window.contentView))
        let editor = try XCTUnwrap(scrollView.documentView as? NSTextView)

        // The first press on an inactive window's text view only activates the
        // window, and a test process stays inactive, so the cursor is put here.
        window.makeFirstResponder(editor)
        try press(window, at: centre(scrollView))
        XCTAssertTrue(window.firstResponder === editor, "a press in the editor took the cursor away")
        // The bottom rim is outside the clip view and inside the box.
        let rim = scrollView.convert(NSPoint(x: scrollView.bounds.midX, y: scrollView.bounds.maxY - 2), to: nil)
        try press(window, at: rim)
        XCTAssertTrue(window.firstResponder === editor, "a press on the editor's rim took the cursor away")

        try press(window, at: NSPoint(x: 200, y: 40))
        XCTAssertTrue(window.firstResponder === window, "the cursor stayed in the editor")
    }

    private func history(onCopy: @escaping (String) -> Void = { _ in }) throws -> (HistoryWindowController, NSWindow, NSTextField) {
        let existing = Set(NSApplication.shared.windows.map { ObjectIdentifier($0) })
        let controller = HistoryWindowController(offscreen: true)
        controller.show(
            history: ["first transcript", "second transcript"],
            recordHotkey: .defaultRecord,
            onCopy: onCopy,
            onClear: {}
        )
        pump(0.6)
        let window = try XCTUnwrap(NSApplication.shared.windows.first {
            !existing.contains(ObjectIdentifier($0)) && $0.title == "History"
        })
        let search = try XCTUnwrap(views(NSTextField.self, in: window.contentView).first {
            $0.placeholderString == "Search transcripts"
        })
        return (controller, window, search)
    }

    private func escape(_ window: NSWindow) throws {
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false,
            keyCode: 53
        )))
        pump(0.5)
    }

    /// Escape empties the search first and closes History second, from the
    /// search field and after a press beside it has taken the cursor out.
    func testEscapeWorksInHistoryAfterAPressBesideTheSearchField() throws {
        for pressesBeside in [false, true] {
            let (controller, window, search) = try history()
            defer { controller.close() }
            try press(window, at: centre(search))
            let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
            editor.insertText("first", replacementRange: NSRange(location: NSNotFound, length: 0))
            pump(0.4)
            func pressBeside() throws {
                guard pressesBeside else { return }
                try press(window, at: NSPoint(x: 200, y: window.frame.height - 14))
                XCTAssertNil(search.currentEditor(), "the cursor stayed in the search field")
            }
            try pressBeside()
            try escape(window)
            XCTAssertEqual(search.stringValue, "", "Escape left the search, pressed beside the field: \(pressesBeside)")
            XCTAssertTrue(controller.isVisible, "one Escape did both steps, pressed beside the field: \(pressesBeside)")
            try escape(window)
            XCTAssertFalse(controller.isVisible, "Escape did not close History, pressed beside the field: \(pressesBeside)")
        }
    }

    /// The hidden button that hears Escape is no stop for the Tab key.
    func testTheEscapeButtonIsNotAKeyViewOfHistory() throws {
        let (controller, window, _) = try history()
        defer { controller.close() }
        let stops = views(NSView.self, in: window.contentView).filter {
            String(describing: type(of: $0)).contains("KeyViewProxy")
        }
        XCTAssertEqual(stops.count, 1, "History has a stop besides Clear history: \(stops.map(\.frame))")
    }

    /// The Clear button in the search box empties it and leaves the cursor there.
    func testClearSearchKeepsTheCursorInTheField() throws {
        let (controller, window, search) = try history()
        defer { controller.close() }
        try press(window, at: centre(search))
        let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
        editor.insertText("first", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(0.4)
        XCTAssertEqual(search.stringValue, "first")
        // The button is the 22 pt square that ends 8 pt inside the 34 pt box.
        let frame = search.convert(search.bounds, to: nil)
        try press(window, at: NSPoint(x: frame.maxX + 8 + 11, y: frame.midY))
        pump(0.4)
        XCTAssertEqual(search.stringValue, "", "the press missed the Clear button")
        XCTAssertNotNil(search.currentEditor(), "Clear left the search field without the cursor")
    }

    /// The largest difference of a channel between two pictures of the strip
    /// that holds the left border of a box, below its rounded corner.
    private func borderDifference(
        _ lhs: WindowCapture.Pixels,
        _ rhs: WindowCapture.Pixels,
        of box: NSView,
        in window: NSWindow
    ) -> Double {
        let frame = box.convert(box.bounds, to: nil)
        let top = window.frame.height - frame.maxY
        var largest = 0.0
        for y in Int((top + 20) * lhs.scale)..<Int((top + frame.height - 20) * lhs.scale) {
            for x in Int(frame.minX * lhs.scale)..<Int((frame.minX + 5) * lhs.scale) {
                let a = lhs.pixel(x, y), b = rhs.pixel(x, y)
                largest = max(largest, abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2))
            }
        }
        return largest
    }

    /// The ring of the multiline editor is there while the cursor is, whether
    /// or not anything was typed.
    func testTheRingOfTheMultilineEditorFollowsTheCursor() throws {
        for types in [false, true] {
            let host = DotWindowHost(title: "Editor", size: CGSize(width: 400, height: 300), offscreen: true)
            defer { host.dismiss(animated: false) }
            host.present { EditorPage() }
            pump(0.4)
            let window = try XCTUnwrap(host.window)
            let scrollView = try XCTUnwrap(DotTextEditor.scrollView(in: window.contentView))
            let editor = try XCTUnwrap(scrollView.documentView as? NSTextView)
            window.makeFirstResponder(nil)
            pump(0.2)
            let before = try XCTUnwrap(WindowCapture.capture(window))
            XCTAssertFalse(before.isBlank)

            window.makeFirstResponder(editor)
            if types { editor.insertText("more ", replacementRange: NSRange(location: 0, length: 0)) }
            pump(0.2)
            let editing = try XCTUnwrap(WindowCapture.capture(window))
            try press(window, at: NSPoint(x: 200, y: 40))
            let after = try XCTUnwrap(WindowCapture.capture(window))

            XCTAssertGreaterThan(
                borderDifference(before, editing, of: scrollView, in: window), 40,
                "the editor holds the cursor and draws no ring, typed: \(types)"
            )
            XCTAssertLessThanOrEqual(
                borderDifference(before, after, of: scrollView, in: window), 2,
                "the ring stayed around the editor, typed: \(types)"
            )
        }
    }

    /// The search box holds an icon and a Clear button beside its text, and a
    /// press on any part of it is a press on the field.
    func testAPressAnywhereInTheSearchBoxKeepsTheCursor() throws {
        let (controller, window, search) = try history()
        defer { controller.close() }
        try press(window, at: centre(search))
        let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
        editor.insertText("first", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(0.4)
        let text = search.convert(search.bounds, to: nil)
        // The text starts 32 pt into the box, which is 34 pt high and ends
        // 38 pt after the text while the Clear button is drawn.
        for (name, point) in [
            ("icon", NSPoint(x: text.minX - 15, y: text.midY)),
            ("left edge", NSPoint(x: text.minX - 30, y: text.midY)),
            ("right edge", NSPoint(x: text.maxX + 35, y: text.midY)),
            ("top edge", NSPoint(x: text.midX, y: text.midY + 16)),
            ("bottom edge", NSPoint(x: text.midX, y: text.midY - 16)),
        ] {
            try press(window, at: point)
            XCTAssertTrue(window.firstResponder === editor, "a press on the \(name) of the search box took the cursor away")
        }
        try press(window, at: NSPoint(x: text.midX, y: text.midY + 21))
        XCTAssertNil(search.currentEditor(), "a press above the search box left the cursor in it")
    }

    /// Dragging a scroll bar is looking around, not leaving the field.
    func testAPressOnAScrollBarKeepsTheCursor() throws {
        let host = DotWindowHost(title: "Editor", size: CGSize(width: 400, height: 300), offscreen: true)
        defer { host.dismiss(animated: false) }
        host.present { EditorPage() }
        pump(0.2)
        let window = try XCTUnwrap(host.window)
        let editor = try XCTUnwrap(DotTextEditor.scrollView(in: window.contentView)?.documentView)
        let scroller = NSScroller(frame: NSRect(x: 380, y: 20, width: 15, height: 100))
        scroller.scrollerStyle = .legacy
        scroller.isEnabled = true
        try XCTUnwrap(window.contentView).addSubview(scroller)
        window.makeFirstResponder(editor)
        try press(window, at: centre(scroller))
        XCTAssertTrue(window.firstResponder === editor, "a press on a scroll bar took the cursor away")
    }

    /// A key the Keychain refuses is typed again, so the cursor goes back to its
    /// field, and a press beside the field sends no key.
    func testARefusedAssistantKeyPutsTheCursorBackInItsField() throws {
        var config = DotConfig.default
        config.assistant.serviceChosen = true
        config.assistant.rewrite.enabled = true
        config.assistant.chat.providerID = "groq"
        var sent: [String] = []
        let host = DotWindowHost(title: "Assistant", size: CGSize(width: 820, height: 600), offscreen: true)
        defer { host.dismiss(animated: false) }
        host.present {
            AssistantPage(
                config: .constant(config),
                onChange: {},
                onSetKey: { key, _, _ in
                    sent.append(key)
                    return "The Keychain refused the key."
                },
                onDeleteKey: { _ in nil }
            )
            .environment(\.settingsHeadless, true)
            .environment(\.assistantKeyedProviders, [])
            .environment(\.assistantConnectionPreview, .notSetUp)
            .frame(width: 820, height: 600, alignment: .top)
        }
        pump(0.4)
        let window = try XCTUnwrap(host.window)
        let key = try XCTUnwrap(views(NSSecureTextField.self, in: window.contentView).first)
        try press(window, at: centre(key))
        let editor = try XCTUnwrap(key.currentEditor() as? NSTextView)
        editor.insertText("dot-test-key", replacementRange: NSRange(location: NSNotFound, length: 0))
        pump(0.3)

        let frame = key.convert(key.bounds, to: nil)
        try press(window, at: NSPoint(x: frame.midX, y: frame.minY - 14))
        XCTAssertNil(key.currentEditor(), "the cursor stayed in the key field")
        XCTAssertEqual(sent, [], "leaving the field sent the key")

        // Connect starts 8 pt after the box, whose rim is 9 pt.
        try press(window, at: NSPoint(x: frame.maxX + 9 + 8 + 25, y: frame.midY))
        pump(0.4)
        XCTAssertEqual(sent, ["dot-test-key"], "the press missed Connect")
        XCTAssertNotNil(key.currentEditor(), "a refused key left its field without the cursor")
    }
}
