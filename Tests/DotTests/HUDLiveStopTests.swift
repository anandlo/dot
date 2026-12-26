import AppKit
import DotCore
import SwiftUI
import XCTest
@testable import Dot

/// What the card does at Stop when live words are on it.
@MainActor
final class HUDLiveStopTests: XCTestCase {
    private static let words = "Send the Q3 numbers to Priya before the standup, and copy me on the reply."

    private func makeHUD() -> HUD {
        XCTAssertTrue(FontFixture.register())
        let hud = HUD(offscreen: true)
        hud.debugSetReduceMotion(false)
        hud.material = .black
        hud.actions = HUDActions(stop: {}, cancel: {}, copy: {}, paste: {}, history: {}, settings: {}, close: {})
        hud.debugPlace(on: HUDEmergenceTests.offscreenNotch)
        addTeardownBlock { @MainActor in hud.hide() }
        return hud
    }

    private func spin(until done: () -> Bool = { false }, within seconds: TimeInterval = 0.4) {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    private func views<V: NSView>(_ type: V.Type, under root: NSView) -> [V] {
        var found = (root as? V).map { [$0] } ?? []
        for child in root.subviews { found += views(type, under: child) }
        return found
    }

    private func record(_ hud: HUD, words: String?) {
        hud.showRecording(elapsed: "0:00")
        if let words { hud.showLiveText(words) }
        spin(until: { hud.debugAppearanceAtRest && hud.debugShellMotion.isSettled }, within: 5)
        spin(within: 0.2)
    }

    func testStoppingWithLiveWordsKeepsTheCardsSizeAndItsWords() throws {
        let hud = makeHUD()
        record(hud, words: Self.words)
        let before = try XCTUnwrap(views(HUDLiveTextNSView.self, under: hud.debugRootView).first, "no live text")

        hud.showTranscribing()

        XCTAssertEqual(hud.debugMode, .working)
        XCTAssertEqual(hud.debugModel.cardSize, HUDState.liveCard.size, "the card shrank at Stop")
        XCTAssertEqual(hud.debugModel.liveText, Self.words, "the words left the card at Stop")
        XCTAssertEqual(hud.debugWordsOpacity, 1, accuracy: 0.001, "the kept words faded out and in again")
        // A slide is over in 0.18 s, so it is looked for after a layout pass
        // and then after every turn of the run loop, not once at the end.
        var slides = Set<String>()
        func look() {
            slides.formUnion(before.subviews.first?.layer?.animationKeys() ?? [])
        }
        hud.debugRootView.layoutSubtreeIfNeeded()
        look()
        spin(until: { look(); return false }, within: 0.3)
        XCTAssertEqual(slides, [], "the words moved at Stop")
        let after = try XCTUnwrap(views(HUDLiveTextNSView.self, under: hud.debugRootView).first, "no live text")
        XCTAssertTrue(before === after, "the words were laid out again, which can show their top for a frame")
        XCTAssertTrue(
            views(LiveVisualizerNSView.self, under: hud.debugRootView).isEmpty,
            "the meter is still on the card after Stop"
        )
    }

    func testStoppingWithoutLiveWordsShowsTheCompactCard() {
        let hud = makeHUD()
        record(hud, words: nil)

        hud.showTranscribing()

        XCTAssertEqual(
            hud.debugModel.cardSize,
            CGSize(width: HUDState.recordingWidth, height: HUDState.recordingHeight)
        )
        XCTAssertEqual(hud.debugModel.liveText, "")
    }

    func testTheTranscriptStillReplacesTheKeptWords() {
        let hud = makeHUD()
        record(hud, words: Self.words)
        hud.showTranscribing()

        hud.showTranscript(text: "Done.", delivery: .pasted, elapsed: "0:04", destination: "Notes")

        XCTAssertEqual(hud.debugModel.liveText, "")
        XCTAssertEqual(hud.debugModel.cardSize, HUD.transcriptSize(text: "Done."))
    }

    /// The pointer finds the cancel button in the header, not in the middle of
    /// the taller card.
    func testTheCancelButtonIsFoundInTheHeaderOfTheKeptCard() throws {
        let hud = makeHUD()
        record(hud, words: Self.words)
        hud.showTranscribing()
        spin(within: 0.3)
        let card = hud.debugCardFrame
        let x = card.maxX - HUDTheme.padding - HUDTheme.actionSize / 2

        hud.debugUpdatePointer(at: CGPoint(x: x, y: card.maxY - HUDState.headerHeight / 2))

        XCTAssertEqual(hud.debugModel.hoveredAction, .cancel)
    }

    /// The pictures of the two cards a stop can show. Written for review when
    /// DOT_STOP_PATH_DIR names a directory.
    func testTheTranscribingCardShowsTheKeptWordsUnderItsHeader() throws {
        let live = try HUDPreview.render(state: .live, showsShadow: false)
        let kept = try HUDPreview.render(state: .transcribingLive, showsShadow: false)
        let compact = try HUDPreview.render(state: .transcribing, showsShadow: false)

        XCTAssertEqual(kept.pixelsWide, live.pixelsWide)
        XCTAssertEqual(kept.pixelsHigh, live.pixelsHigh)
        let inset = Int(HUD.shadowPadding) * 2
        let bodyTop = inset + Int(HUDState.headerHeight) * 2
        let bodyBottom = inset + Int(HUDState.liveHeight - 6) * 2
        var differing = 0
        var bright = 0
        for y in bodyTop..<bodyBottom {
            for x in stride(from: inset + 40, to: live.pixelsWide - inset - 40, by: 2) {
                let one = try XCTUnwrap(live.colorAt(x: x, y: y))
                let other = try XCTUnwrap(kept.colorAt(x: x, y: y))
                if one.redComponent > 0.3 { bright += 1 }
                if abs(one.redComponent - other.redComponent) > 0.1 { differing += 1 }
            }
        }
        XCTAssertGreaterThan(bright, 200, "the live card drew no words to keep")
        XCTAssertLessThan(differing, bright / 50, "the words moved or changed at Stop")

        guard let path = ProcessInfo.processInfo.environment["DOT_STOP_PATH_DIR"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, image) in [("live", live), ("transcribing-live", kept), ("transcribing", compact)] {
            try XCTUnwrap(image.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("stop-\(name).png"))
        }
    }
}
