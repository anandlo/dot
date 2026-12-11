import AppKit
import Darwin
import DotCore
import os
import SwiftUI
import XCTest
@testable import Dot

@MainActor
final class SettingsWindowRetentionTests: XCTestCase {
    func testCloseClearsTheTypedSecretAndReopenShowsAnEmptyKeyField() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        let keyField = KeyField()
        show(controller, store: store, tab: 1, keyField: keyField)
        pump(0.2)

        keyField.text = "sk-secret-that-must-not-survive"
        pump(0.1)
        XCTAssertEqual(keyField.text, "sk-secret-that-must-not-survive")

        controller.close()
        pump(0.1)
        XCTAssertEqual(keyField.text, "", "the typed key stayed in shared state after close")

        show(controller, store: store, tab: 1, keyField: keyField)
        pump(0.2)
        let window = try settingsWindow()
        let secure = secureFields(in: window.contentView)
        XCTAssertFalse(secure.isEmpty, "the key field was not found after reopen")
        XCTAssertTrue(secure.allSatisfy { ($0.stringValue as String).isEmpty },
                      "a retained key field showed the old secret")
    }

    func testRetainedCloseCallsOnCloseExactlyOncePerClose() throws {
        XCTAssertTrue(FontFixture.register())
        var closes = 0
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        show(controller, store: store, onClose: { closes += 1 })
        pump(0.2)
        controller.close()
        pump(0.1)
        XCTAssertEqual(closes, 1)
        controller.close()
        pump(0.1)
        XCTAssertEqual(closes, 1, "a second close notified again")
        show(controller, store: store, onClose: { closes += 1 })
        pump(0.2)
        controller.close()
        pump(0.1)
        XCTAssertEqual(closes, 2)
    }

    func testConfigChangedWhileClosedIsShownOnReopen() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        show(controller, store: store)
        pump(0.2)
        controller.close()
        pump(0.1)

        store.config.recordingMode = .hold
        show(controller, store: store)
        pump(0.2)
        let window = try settingsWindow()
        let select = selects(label: "Recording mode", in: window.contentView).first
        let value = select?.accessibilityValue() as? String ?? ""
        XCTAssertEqual(value, RecordingMode.hold.title,
                       "the retained view did not read the config written while closed")
    }

    func testReopenUsesTheRequestedTabAndClearsFocus() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        let selection = SettingsReplaySelection()
        show(controller, store: store, tab: 3, selection: selection)
        pump(0.2)
        selection.page = .about
        pump(0.2)
        let window = try settingsWindow()
        window.makeFirstResponder(window.contentView)
        controller.close()
        pump(0.1)
        XCTAssertFalse(window.isVisible, "the closed window stayed in the window list")

        show(controller, store: store, tab: 0, selection: selection)
        pump(0.2)
        let reopened = try settingsWindow()
        XCTAssertTrue(reopened.isVisible)
        XCTAssertFalse(reopened.firstResponder === window.contentView,
                       "the old first responder survived close and reopen")
        let generalSelect = selects(label: "Recording mode", in: reopened.contentView).first
        XCTAssertNotNil(generalSelect, "reopen did not apply the requested General tab")
    }

    func testAboutRevisitReusesItsPageHost() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        let selection = SettingsReplaySelection()
        show(controller, store: store, tab: 4, selection: selection)
        pump(0.3)
        let window = try settingsWindow()
        let first = aboutHost(in: window.contentView)
        XCTAssertNotNil(first, "the About page did not build a scroll host")
        let hostsBefore = DotPageScrollHostView.debugInitCount

        selection.page = .general
        pump(0.2)
        selection.page = .about
        pump(0.3)
        let second = aboutHost(in: try settingsWindow().contentView)
        XCTAssertEqual(DotPageScrollHostView.debugInitCount, hostsBefore,
                       "a revisit allocated a new page host")
        XCTAssertTrue(first === second, "the About page host was rebuilt on revisit")
    }

    func testRetainedRevisitDoesNotReplaceCachedPageRoots() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        let selection = SettingsReplaySelection()
        show(controller, store: store, tab: 0, selection: selection)
        pump(0.3)
        selection.page = .provider
        pump(0.2)
        selection.page = .general
        pump(0.2)
        DotPageScrollHostView.debugResetRootViewUpdateCount()

        selection.page = .provider
        pump(0.2)
        selection.page = .general
        pump(0.2)
        XCTAssertEqual(DotPageScrollHostView.debugRootViewUpdateCount, 0,
                       "a cached page root was rebuilt on revisit")
    }

    func testRevealDoesNotResizeAnAlreadySizedWindow() throws {
        XCTAssertTrue(FontFixture.register())
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        show(controller, store: store)
        pump(0.2)
        DotWindowHost.debugResetSetContentSizeCount()
        controller.close()
        pump(0.1)
        show(controller, store: store)
        pump(0.2)
        XCTAssertEqual(DotWindowHost.debugSetContentSizeCount, 0,
                       "reopen resized a window that already had the content size")
    }

    func testSelectControllerInitializationDoesNotAllocateItsPanel() {
        DotSelectPanel.debugResetInitCount()
        let before = DotSelectPanel.debugInitCount
        _ = DotSelectListController()
        XCTAssertEqual(DotSelectPanel.debugInitCount, before,
                       "a page switch paid for a select panel before any list opened")
    }

    func testFootprintDeltaForRetainedWindow() throws {
        XCTAssertTrue(FontFixture.register())
        func measure(_ retain: Bool) -> Int64 {
            DotWindowHost.debugRetainOverride = retain
            defer { DotWindowHost.debugRetainOverride = nil }
            let controller = SettingsWindowController(offscreen: true)
            let store = ConfigStore(config: .default)
            show(controller, store: store)
            pump(0.15)
            let before = Int64(probeFootprintBytes())
            controller.close()
            pump(0.15)
            let after = Int64(probeFootprintBytes())
            return after - before
        }
        _ = measure(true)
        _ = measure(false)
        let retained = measure(true)
        let ordinary = measure(false)
        print(String(
            format: "SETTINGS_FOOTPRINT retained_bytes=%lld ordinary_bytes=%lld delta_bytes=%lld",
            retained, ordinary, retained - ordinary))
        // phys_footprint is page-granular and can read zero. Only the
        // retention budget is meaningful; allocator movement is not.
        XCTAssertLessThanOrEqual(
            retained - ordinary,
            25 * 1024 * 1024,
            "retaining the Settings window exceeded the 25 MB footprint budget")
    }

    func testClosingAnotherDotWindowLeavesTheSettingsKeyAlone() {
        let notices = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: .dotSettingsDidClose, object: nil, queue: .main) { _ in
                notices.withLock { $0 += 1 }
            }
        defer { NotificationCenter.default.removeObserver(token) }
        for animated in [false, true] {
            let host = DotWindowHost(title: "History", size: CGSize(width: 300, height: 200), offscreen: true)
            host.present { Text("History") }
            pump(0.1)
            host.window?.performClose(nil)
            pump(0.1)
            host.present { Text("History") }
            pump(0.1)
            host.dismiss(animated: animated)
            pump(0.5)
        }
        XCTAssertEqual(notices.withLock { $0 }, 0, "closing a window other than Settings posted the Settings close notice")
    }

    func testEveryClosePathClearsTheSecretAndNotifiesOnce() throws {
        XCTAssertTrue(FontFixture.register())
        enum ClosePath: String, CaseIterable {
            case performClose
            case closeButton
            case dismiss
            case windowClose
        }

        func run(_ path: ClosePath) throws {
            let controller = SettingsWindowController(offscreen: true)
            let store = ConfigStore(config: .default)
            let keyField = KeyField()
            var closes = 0
            let notices = OSAllocatedUnfairLock(initialState: 0)
            show(controller, store: store, tab: 1, keyField: keyField,
                 onClose: { closes += 1 })
            pump(0.2)
            let window = try settingsWindow()
            keyField.text = "sk-\(path.rawValue)"
            pump(0.1)

            let token = NotificationCenter.default.addObserver(
                forName: .dotSettingsDidClose, object: nil, queue: .main) { _ in
                    notices.withLock { $0 += 1 }
                }
            defer { NotificationCenter.default.removeObserver(token) }

            switch path {
            case .performClose:
                window.performClose(nil)
            case .closeButton:
                window.standardWindowButton(.closeButton)?.performClick(nil)
            case .dismiss:
                controller.close()
            case .windowClose:
                window.close()
            }
            pump(0.2)

            let noticeCount = notices.withLock { $0 }
            XCTAssertEqual(noticeCount, 1, "\(path.rawValue) posted \(noticeCount) close notices")
            XCTAssertEqual(closes, 1, "\(path.rawValue) called onClose \(closes) times")
            XCTAssertEqual(keyField.text, "", "\(path.rawValue) left the typed key in state")

            show(controller, store: store, tab: 1, keyField: keyField,
                 onClose: { closes += 1 })
            pump(0.2)
            let reopened = try settingsWindow()
            XCTAssertTrue(reopened.isVisible, "\(path.rawValue) window did not reveal")
            let secure = secureFields(in: reopened.contentView)
            XCTAssertTrue(secure.allSatisfy { ($0.stringValue as String).isEmpty },
                          "\(path.rawValue) reopen showed the old key")
        }

        for path in ClosePath.allCases { try run(path) }
    }

    func testReopenUsesTheLatestProvidersList() throws {
        XCTAssertTrue(FontFixture.register())
        let base = MenuBuilder.providerRows(config: .default) { _ in false }
        let withoutKey = base.map { provider -> MenuProvider in
            var copy = provider
            copy.hasKey = false
            return copy
        }
        let withKey = base.map { provider -> MenuProvider in
            var copy = provider
            copy.hasKey = true
            return copy
        }
        let controller = SettingsWindowController(offscreen: true)
        let store = ConfigStore(config: .default)
        show(controller, store: store, tab: 1, providers: withoutKey)
        pump(0.2)
        controller.close()
        pump(0.1)
        show(controller, store: store, tab: 1, providers: withKey)
        pump(0.2)
        let window = try settingsWindow()
        let field = secureFields(in: window.contentView).first
        XCTAssertEqual(field?.placeholderString, "Replace the API key",
                       "the retained view kept the first providers list")
    }

    // MARK: - Fixtures

    private func show(
        _ controller: SettingsWindowController,
        store: ConfigStore,
        tab: Int = 0,
        providers providedProviders: [MenuProvider]? = nil,
        keyField: KeyField? = nil,
        selection: SettingsReplaySelection? = nil,
        onClose: @escaping () -> Void = {}
    ) {
        let providers = providedProviders
            ?? MenuBuilder.providerRows(config: store.config) { _ in false }
        controller.show(
            store: store,
            providers: providers,
            tab: tab,
            onChange: {},
            onSetAPIKey: { _, _ in nil },
            onChangeShortcut: {},
            onClose: onClose,
            selectionBinding: selection,
            keyField: keyField
        )
    }

    private func settingsWindow() throws -> NSWindow {
        let windows = NSApplication.shared.windows.filter { $0.title == "Dot Settings" }
        return try XCTUnwrap(windows.last, "no Settings window exists")
    }

    private func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private func secureFields(in view: NSView?) -> [NSSecureTextField] {
        guard let view else { return [] }
        var found = (view as? NSSecureTextField).map { [$0] } ?? []
        for sub in view.subviews { found += secureFields(in: sub) }
        return found
    }

    private func aboutHost(in view: NSView?) -> DotPageScrollHostView? {
        guard let view else { return nil }
        if let host = view as? DotPageScrollHostView, host.scrollView.surface == "about" {
            return host
        }
        for sub in view.subviews {
            if let found = aboutHost(in: sub) { return found }
        }
        return nil
    }

    private func selects(label: String, in view: NSView?) -> [DotSelectAccessibilityView] {
        guard let view else { return [] }
        var found: [DotSelectAccessibilityView] = []
        if let select = view as? DotSelectAccessibilityView, select.accessibilityLabel() == label {
            found.append(select)
        }
        for sub in view.subviews { found += selects(label: label, in: sub) }
        return found
    }

    @inline(__always)
    private func probeFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { integerPointer in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), integerPointer, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }
}
