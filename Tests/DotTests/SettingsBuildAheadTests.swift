import AppKit
import DotCore
import os
import SwiftUI
import XCTest
@testable import Dot

/// The Settings window built before anyone opens it: it stays out of sight and
/// silent, and the first opening shows the pages it already holds.
@MainActor
final class SettingsBuildAheadTests: XCTestCase {
    private var builtController: SettingsWindowController?

    override func setUp() async throws {
        try await super.setUp()
        XCTAssertTrue(FontFixture.register())
    }

    override func tearDown() async throws {
        builtController?.close()
        builtController = nil
        try await super.tearDown()
    }

    func testTheFirstOpeningShowsThePagesBuiltAhead() throws {
        let controller = SettingsWindowController(offscreen: true)
        builtController = controller
        let store = ConfigStore(config: .default)
        let selection = SettingsReplaySelection()
        let hostsBefore = DotPageScrollHostView.debugInitCount

        show(controller, store: store, selection: selection, reveal: false)
        pump(0.1)
        XCTAssertEqual(DotPageScrollHostView.debugInitCount, hostsBefore, "the window's own step built a page")
        var steps = 0
        while controller.canBuildAhead, steps < 20 {
            controller.buildNextPage()
            pump(0.05)
            steps += 1
        }
        XCTAssertEqual(steps, 5)
        XCTAssertEqual(DotPageScrollHostView.debugInitCount - hostsBefore, 5)
        XCTAssertFalse(controller.isVisible, "building ahead put the window on screen")

        show(controller, store: store, selection: selection)
        for page in [SettingsView.Page.provider, .shortcuts, .appearance, .assistant, .general] {
            selection.page = page
            pump(0.1)
        }
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(DotPageScrollHostView.debugInitCount - hostsBefore, 5, "a visit built a page again")
        selection.page = .about
        pump(0.1)
        XCTAssertEqual(DotPageScrollHostView.debugInitCount - hostsBefore, 6, "About was not built by its visit")
    }

    func testAChangeBeforeTheFirstOpeningIsDrawnButNotReported() throws {
        let controller = SettingsWindowController(offscreen: true)
        builtController = controller
        let store = ConfigStore(config: .default)
        var changes = 0
        show(controller, store: store, reveal: false) { changes += 1 }
        while controller.canBuildAhead { controller.buildNextPage() }
        pump(0.1)

        store.config.recordingMode = .hold
        pump(0.2)
        XCTAssertEqual(changes, 0, "a window nobody has opened reported a change")

        show(controller, store: store) { changes += 1 }
        pump(0.2)
        XCTAssertEqual(changes, 0, "the opening reported an older change")
        let host = try XCTUnwrap(visibleHost(in: try settingsWindow().contentView))
        let mode = views(DotSelectAccessibilityView.self, in: host)
            .first { $0.accessibilityLabel() == "Recording mode" }
        XCTAssertEqual(mode?.accessibilityValue() as? String, RecordingMode.hold.title)

        store.config.recordingMode = .toggle
        pump(0.2)
        XCTAssertEqual(changes, 1, "a change in the open window was not reported")
    }

    func testReopeningRedrawsTheOpenPageOnceOrTwice() throws {
        let controller = SettingsWindowController(offscreen: true)
        builtController = controller
        let store = ConfigStore(config: .default)
        show(controller, store: store, reveal: false)
        while controller.canBuildAhead {
            controller.buildNextPage()
            pump(0.05)
        }
        show(controller, store: store)
        pump(0.3)
        controller.close()
        pump(0.2)

        let host = try XCTUnwrap(visibleHost(in: try settingsWindow().contentView))
        let before = host.debugRootViewUpdateCount
        show(controller, store: store)
        pump(0.3)
        XCTAssertLessThanOrEqual(host.debugRootViewUpdateCount - before, 2,
                                 "the outer view was evaluated again for changes it does not read")
    }

    func testAnUnopenedWindowReadsNoKeyAndAsksNoService() throws {
        try checkSilence(speechPageBuiltAfterTheOpening: false)
    }

    func testAFirstOpeningOnSpeechToTextChecksTheKeyOnce() throws {
        try checkSilence(speechPageBuiltAfterTheOpening: false, opensOnGeneral: false)
    }

    func testAFirstOpeningOnAboutShowsAbout() throws {
        let controller = SettingsWindowController(offscreen: true)
        builtController = controller
        let store = ConfigStore(config: .default)
        show(controller, store: store, reveal: false)
        while controller.canBuildAhead { controller.buildNextPage() }
        pump(0.1)
        let built = views(DotPageScrollHostView.self, in: try settingsWindow().contentView)

        show(controller, store: store, tab: SettingsView.Page.about.rawValue)
        pump(0.3)
        let shown = try XCTUnwrap(visibleHost(in: try settingsWindow().contentView))
        XCTAssertFalse(built.contains { $0 === shown }, "the opening showed a page built ahead instead of About")
    }

    func testTheWindowIsCentredAtItsFirstOpeningAndThenKeepsItsPlace() throws {
        let host = DotWindowHost(title: "Placement", size: CGSize(width: 400, height: 300), retainOnClose: true)
        host.replaceContent { Text("Placement") }
        let window = try XCTUnwrap(host.window)
        defer { window.close() }
        let centred = window.frame.origin
        let moved = NSPoint(x: centred.x - 60, y: centred.y - 40)

        window.setFrameOrigin(moved)
        host.placeForReveal()
        XCTAssertEqual(window.frame.origin, centred, "the first opening kept the place it was built at")

        window.setFrameOrigin(moved)
        host.placeForReveal()
        XCTAssertEqual(window.frame.origin, moved, "a later opening moved the window")
        XCTAssertFalse(window.isVisible)
    }

    func testAPageBuiltBehindAnOpenedWindowReadsNoKeyBeforeItsVisit() throws {
        try checkSilence(speechPageBuiltAfterTheOpening: true)
    }

    private func checkSilence(speechPageBuiltAfterTheOpening late: Bool, opensOnGeneral: Bool = true) throws {
        let provider = "openai"
        var config = DotConfig.default
        config.provider = provider
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let fetches = OSAllocatedUnfairLock(initialState: 0)
        let cache = CredentialCache(reader: { _ in
            reads.withLock { $0 += 1 }
            return .missing
        }, logsReads: false)
        let store = ConfigStore(config: config)
        let request = SettingsPageRequest(tab: 0, providers: MenuBuilder.providerRows(config: config) { _ in false })
        let view = SettingsView(
            store: store,
            providers: request.providers,
            onChange: {},
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            credentials: SpeechCredentialChecks(cache: cache),
            credentialCache: cache,
            modelFetch: { _, _, _, _ in
                fetches.withLock { $0 += 1 }
                return []
            }
        )
        .environment(\.settingsPageRequest, request)
        .environment(\.settingsHeadless, false)
        let window = NSWindow(
            contentRect: NSRect(x: -20000, y: 0, width: 760, height: 560),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: view)
        defer { window.contentViewController = nil }
        window.contentView?.layoutSubtreeIfNeeded()

        request.pagesBuiltAhead = late ? [.general] : [.general, .provider, .assistant]
        pump(0.3)
        store.config.provider = "groq"
        pump(0.8)
        XCTAssertEqual(reads.withLock { $0 }, 0, "an unopened window read a key")
        XCTAssertEqual(fetches.withLock { $0 }, 0, "an unopened window asked a service")

        if opensOnGeneral {
            request.revision += 1
            pump(0.1)
            if late { request.pagesBuiltAhead.insert(.provider) }
            pump(0.8)
            XCTAssertEqual(reads.withLock { $0 }, 0, "opening General read a key")
        }

        request.tab = 1
        request.revision += 1
        pump(1)
        XCTAssertGreaterThan(reads.withLock { $0 }, 0, "the first visit did not check the key")
        XCTAssertEqual(fetches.withLock { $0 }, 1, "the first visit did not ask for the models once")
    }

    private func show(
        _ controller: SettingsWindowController,
        store: ConfigStore,
        selection: SettingsReplaySelection? = nil,
        reveal: Bool = true,
        tab: Int = 0,
        onChange: @escaping () -> Void = {}
    ) {
        controller.show(
            store: store,
            providers: MenuBuilder.providerRows(config: store.config) { _ in false },
            tab: tab,
            onChange: onChange,
            onSetAPIKey: { _, _, _ in nil },
            onChangeShortcut: {},
            selectionBinding: selection,
            reveal: reveal
        )
    }

    private func settingsWindow() throws -> NSWindow {
        try XCTUnwrap(NSApp.windows.last { $0.title == "Dot Settings" })
    }

    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    private func visibleHost(in view: NSView?) -> DotPageScrollHostView? {
        views(DotPageScrollHostView.self, in: view).first { !$0.isHiddenOrHasHiddenAncestor }
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }
}
