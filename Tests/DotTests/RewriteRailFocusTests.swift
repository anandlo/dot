import AppKit
@testable import Dot
import DotCore
import SwiftUI
import XCTest

/// A click on a style must not give the style row keyboard focus.
///
/// The island's panel becomes key while its text is being edited. A row that
/// took focus from the click that follows would draw the system's blue focus
/// ring around the styles. Keyboard navigation still reaches the row.
@MainActor
final class RewriteRailFocusTests: XCTestCase {
    func testAClickOnAStyleInAKeyPanelDoesNotFocusTheRow() throws {
        _ = NSApplication.shared
        try XCTSkipIf(
            NSApp.isFullKeyboardAccessEnabled,
            "keyboard navigation is on, so the row is meant to take focus"
        )
        let styles = RewriteStyle.builtIns
        let row = RewriteChipRow(
            choices: styles,
            activeStyleID: nil,
            isStreaming: false,
            reduceMotion: true,
            versions: [RewriteVersion.original(text: "The words.")],
            selectedVersionID: 0,
            onSelect: { _ in }
        )
        .frame(width: HUDState.transcriptWidth - HUDTheme.padding * 2)
        let host = NSHostingView(rootView: AnyView(row))
        host.frame = NSRect(x: 0, y: 0, width: 528, height: HUDRewriteLayout.chipHeight)
        let panel = OffscreenHUDPanel(size: host.frame.size)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.ignoresMouseEvents = false
        panel.contentView = host
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        settle(host)

        // The panel is key the way an inline edit leaves it.
        panel.allowsKey = true
        panel.makeKey()
        panel.makeFirstResponder(nil)
        settle(host)
        XCTAssertTrue(panel.isKeyWindow, "the fixture could not make the panel key")
        XCTAssertTrue(panel.firstResponder === panel)

        let rail = try XCTUnwrap(HUD.chipRowScrollView(in: host), "the row has no rail")
        let railFrame = rail.convert(rail.bounds, to: nil)
        let point = NSPoint(x: railFrame.minX + 40, y: railFrame.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0
            ))
            panel.sendEvent(event)
        }
        settle(host)

        let responder = panel.firstResponder
        XCTAssertTrue(
            responder === panel,
            "the click gave keyboard focus to \(responder.map { String(describing: type(of: $0)) } ?? "nil")"
        )
    }

    private func settle(_ host: NSView) {
        let deadline = Date().addingTimeInterval(0.3)
        while Date() < deadline {
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }
}
