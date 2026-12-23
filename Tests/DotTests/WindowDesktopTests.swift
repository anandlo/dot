import AppKit
import SwiftUI
import XCTest
@testable import Dot

/// Dot's windows open on the desktop the person is looking at.
///
/// macOS can take a hidden window off the desktops it belongs to, while the
/// window still says that it joins all of them. Ordering it front then shows it
/// where nobody looks. Taking the window off its desktops here is what macOS
/// does there, and it works on a Mac with a single desktop.
@MainActor
final class WindowDesktopTests: XCTestCase {
    func testTheIslandComesToTheCurrentDesktop() throws {
        for screen in [nil, HUDEmergenceTests.offscreenNotch] {
            let hud = HUD(offscreen: true)
            hud.material = .black
            if let screen { hud.debugPlace(on: screen) }
            defer { hud.hide() }
            hud.showRecording(elapsed: "0:00")
            try waitUntil(hud.debugPanel, isOnTheCurrentDesktop: true)
            hud.hide()
            try wait { !hud.debugPanelVisible }

            try takeOffItsDesktops(hud.debugPanel)
            hud.showRecording(elapsed: "0:00")
            try waitUntil(hud.debugPanel, isOnTheCurrentDesktop: true)
        }
    }

    /// The next card brings an island back that is up on another desktop.
    func testTheNextCardBringsAVisibleIslandBack() throws {
        for screen in [nil, HUDEmergenceTests.offscreenNotch] {
            let hud = HUD(offscreen: true)
            hud.material = .black
            if let screen { hud.debugPlace(on: screen) }
            defer { hud.hide() }
            hud.showMessage(text: "A message")
            try waitUntil(hud.debugPanel, isOnTheCurrentDesktop: true)

            try takeOffItsDesktops(hud.debugPanel)
            hud.showRecording(elapsed: "0:00")
            try waitUntil(hud.debugPanel, isOnTheCurrentDesktop: true)
        }
    }

    /// An island left on one desktop is back on all of them, so it follows a
    /// person who changes desktops during a take. On a Mac with one desktop
    /// there is no other to leave it on, and this then checks nothing new.
    func testTheIslandIsBackOnEveryDesktop() throws {
        let hud = HUD(offscreen: true)
        hud.material = .black
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        defer { hud.hide() }
        hud.showRecording(elapsed: "0:00")
        try wait { self.desktops(of: hud.debugPanel).count == Self.allDesktops().count }
        hud.hide()
        try wait { !hud.debugPanelVisible }

        let left = try XCTUnwrap(Self.allDesktops().first { !Self.currentDesktops().contains($0) } ?? Self.allDesktops().first)
        remove(hud.debugPanel, from: Self.allDesktops().filter { $0 != left })
        try wait { self.desktops(of: hud.debugPanel) == [left] }
        hud.showRecording(elapsed: "0:00")
        try wait { self.desktops(of: hud.debugPanel).count == Self.allDesktops().count }
    }

    /// A person who changes desktops during a take keeps the island in view.
    func testAChangeOfDesktopBringsTheIslandAlong() throws {
        let hud = HUD(offscreen: true)
        hud.material = .black
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        defer { hud.hide() }
        hud.showRecording(elapsed: "0:00")
        try waitUntil(hud.debugPanel, isOnTheCurrentDesktop: true)

        try takeOffItsDesktops(hud.debugPanel)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        try waitUntil(hud.debugPanel, isOnTheCurrentDesktop: true)
    }

    func testThePaletteComesToTheCurrentDesktop() throws {
        _ = NSApplication.shared
        OffscreenPalette.install()
        defer { OffscreenPalette.restore() }
        let palette = PaletteController(activates: false)
        defer { palette.dismiss() }
        palette.show(entries: [], insert: { _ in }, copy: { _ in })
        try waitUntil(palette.debugPanel, isOnTheCurrentDesktop: true)
        palette.dismiss()

        try takeOffItsDesktops(palette.debugPanel)
        palette.show(entries: [], insert: { _ in }, copy: { _ in })
        try waitUntil(palette.debugPanel, isOnTheCurrentDesktop: true)
    }

    func testASettingsWindowReopensOnTheCurrentDesktop() throws {
        let host = DotWindowHost(
            title: "Settings", size: CGSize(width: 400, height: 300), offscreen: true, retainOnClose: true
        )
        host.present { Text("Settings") }
        let window = try XCTUnwrap(host.window)
        defer { window.orderOut(nil) }
        let behavior = window.collectionBehavior
        try waitUntil(window, isOnTheCurrentDesktop: true)
        host.dismiss(animated: false)
        XCTAssertFalse(window.isVisible)

        // A closed window keeps the desktop it was closed on. A Mac with one
        // desktop has no other to leave it on, and the test then checks only
        // that the window opens again as it was.
        if let other = Self.allDesktops().first(where: { !Self.currentDesktops().contains($0) }) {
            let deadline = Date().addingTimeInterval(5)
            repeat {
                CGSAddWindowsToSpaces(CGSMainConnectionID(), [window.windowNumber] as CFArray, [other] as CFArray)
                remove(window, from: Self.allDesktops().filter { $0 != other })
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            } while Date() < deadline && desktops(of: window) != [other]
            guard desktops(of: window) == [other], !window.isOnActiveSpace else { throw StillOnADesktop() }
        }
        host.reveal()
        try waitUntil(window, isOnTheCurrentDesktop: true)
        XCTAssertEqual(window.collectionBehavior, behavior)
    }

    // MARK: - Desktops

    /// macOS puts a window that is up, or was a moment ago, back on its last
    /// desktop, so the window is hidden first and taken off until it stays off.
    private func takeOffItsDesktops(_ window: NSWindow) throws {
        let wasVisible = window.isVisible
        window.orderOut(nil)
        let deadline = Date().addingTimeInterval(5)
        repeat {
            remove(window, from: Self.allDesktops())
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline && (window.isOnActiveSpace || !desktops(of: window).isEmpty)
        if wasVisible { window.orderFrontRegardless() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        guard !window.isOnActiveSpace, desktops(of: window).isEmpty else { throw StillOnADesktop() }
    }

    private struct StillOnADesktop: Error {}

    private func waitUntil(
        _ window: NSWindow, isOnTheCurrentDesktop expected: Bool, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        try wait(file: file, line: line) { window.isOnActiveSpace == expected && self.desktops(of: window).isEmpty != expected }
    }

    private func wait(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func desktops(of window: NSWindow) -> [Int] {
        CGSCopySpacesForWindows(CGSMainConnectionID(), 7, [window.windowNumber] as CFArray) as? [Int] ?? []
    }

    private func remove(_ window: NSWindow, from desktops: [Int]) {
        CGSRemoveWindowsFromSpaces(CGSMainConnectionID(), [window.windowNumber] as CFArray, desktops as CFArray)
    }

    private static func currentDesktops() -> [Int] {
        let displays = CGSCopyManagedDisplaySpaces(CGSMainConnectionID()) as? [[String: Any]] ?? []
        return displays.compactMap { ($0["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? Int }
    }

    private static func allDesktops() -> [Int] {
        let displays = CGSCopyManagedDisplaySpaces(CGSMainConnectionID()) as? [[String: Any]] ?? []
        return displays.flatMap { $0["Spaces"] as? [[String: Any]] ?? [] }.compactMap { $0["ManagedSpaceID"] as? Int }
    }
}

// AppKit says only whether a window is on the current desktop. These calls of
// the window server list and change its desktops; only tests use them.
@_silgen_name("CGSMainConnectionID")
private func CGSMainConnectionID() -> UInt32
@_silgen_name("CGSCopySpacesForWindows")
private func CGSCopySpacesForWindows(_ connection: UInt32, _ mask: Int32, _ windows: CFArray) -> CFArray?
@_silgen_name("CGSCopyManagedDisplaySpaces")
private func CGSCopyManagedDisplaySpaces(_ connection: UInt32) -> CFArray?
@_silgen_name("CGSRemoveWindowsFromSpaces")
private func CGSRemoveWindowsFromSpaces(_ connection: UInt32, _ windows: CFArray, _ spaces: CFArray)
@_silgen_name("CGSAddWindowsToSpaces")
private func CGSAddWindowsToSpaces(_ connection: UInt32, _ windows: CFArray, _ spaces: CFArray)
