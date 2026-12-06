import AppKit
@testable import Dot
import DotCore
import SwiftUI
import XCTest

/// The live partial of the recording card, without an engine or a microphone.
@MainActor
final class HUDLiveTests: XCTestCase {
    func testTheModelStartsWithoutLiveText() {
        let model = HUDModel()

        XCTAssertEqual(model.liveText, "")
        XCTAssertEqual(model.cardSize, HUDState.recordingCard.size)
    }

    func testLiveTextExpandsOnlyTheRecordingCard() {
        let model = HUDModel()
        model.mode = .recording(elapsed: "0:02")
        model.cardSize = HUDState.recordingCard.size

        model.showLiveText("A live partial sentence.")

        XCTAssertEqual(model.liveText, "A live partial sentence.")
        XCTAssertEqual(model.cardSize, HUDState.liveCard.size)
        XCTAssertEqual(model.cardSize, HUDCardSpec(width: 520, height: 91).size)

        model.showLiveText("   ")

        XCTAssertEqual(model.liveText, "")
        XCTAssertEqual(model.cardSize, HUDState.recordingCard.size)
    }

    func testALatePartialCannotEnterAnotherState() {
        let model = HUDModel()
        model.mode = .working
        model.cardSize = HUDState.recordingCard.size

        model.showLiveText("A partial that arrived after Stop.")

        XCTAssertEqual(model.liveText, "")
        XCTAssertEqual(model.cardSize, HUDState.recordingCard.size)
    }

    func testTheClockDoesNotEraseTheLiveText() {
        let model = HUDModel()
        model.mode = .recording(elapsed: "0:00")
        model.showLiveText("The words keep their place.")

        model.updateRecording(elapsed: "0:09")

        XCTAssertEqual(model.liveText, "The words keep their place.")
        XCTAssertEqual(model.mode, .recording(elapsed: "0:09"))
        XCTAssertEqual(model.cardSize, HUDState.liveCard.size)
    }

    func testClearingTheLiveTextLeavesTheStateToTheCaller() {
        let model = HUDModel()
        model.mode = .recording(elapsed: "0:04")
        model.showLiveText("A sentence that is about to end.")

        model.clearLiveText()

        XCTAssertEqual(model.liveText, "")
        XCTAssertEqual(model.mode, .recording(elapsed: "0:04"))
        XCTAssertEqual(model.cardSize, HUDState.liveCard.size)
    }

    func testTheLiveStateRendersAtItsCardSize() throws {
        let image = try HUDPreview.render(state: .live, showsShadow: false)
        let inset = Int(HUD.shadowPadding * 2)

        XCTAssertEqual(image.pixelsWide, Int(HUDState.liveWidth) * 2 + inset * 2)
        XCTAssertEqual(image.pixelsHigh, Int(HUDState.liveHeight) * 2 + inset * 2)

        for (x, y) in [
            (0, 0),
            (image.pixelsWide - 1, 0),
            (0, image.pixelsHigh - 1),
            (image.pixelsWide - 1, image.pixelsHigh - 1),
        ] {
            let color = try XCTUnwrap(image.colorAt(x: x, y: y))
            XCTAssertEqual(color.alphaComponent, 0, accuracy: 0.001, "corner (\(x), \(y)) is not transparent")
        }

        let middle = try XCTUnwrap(
            image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)
        )
        XCTAssertGreaterThan(middle.alphaComponent, 0.9)
    }

    /// The newest line keeps the card's vertical padding below it.
    func testTheNewestLineKeepsTheCardsPaddingBelowIt() throws {
        let profile = try liveBodyInk(text: "Hey Priya, so the Q3 numbers are in the shared folder now.")
        let lowest = try XCTUnwrap(profile.lastIndex { $0 > 0.3 }, "the live partial drew no ink")
        let clearance = CGFloat(profile.count - 1 - lowest) / 2

        XCTAssertGreaterThanOrEqual(clearance, 12, "the newest line's ink ends \(clearance) pt above the card's edge")
    }

    /// A sentence that wraps once shows both lines whole, with the padding
    /// below the newest.
    func testTwoLinesFitWholeAboveThePadding() throws {
        let profile = try liveBodyInk(
            text: "Hey Priya, so the Q3 numbers are in the shared folder now. Can we maybe go through them before stand up tomorrow?"
        )
        let lines = inkBands(profile)
        XCTAssertEqual(lines.count, 2, "the body shows \(lines.count) lines")
        guard lines.count == 2 else { return }
        let older = lines[0].count, newer = lines[1].count
        let clearance = CGFloat(profile.count - 1 - lines[1].upperBound) / 2

        XCTAssertLessThanOrEqual(abs(older - newer), 3, "the older line is \(older) rows tall, the newer \(newer)")
        XCTAssertGreaterThanOrEqual(clearance, 12, "the newest line's ink ends \(clearance) pt above the card's edge")
    }

    /// A partial longer than the card shows its newest two lines; the lines
    /// before them leave the body entirely instead of showing a cut glyph
    /// under the header.
    func testOlderLinesLeaveNoCutGlyphUnderTheHeader() throws {
        let profile = try liveBodyInk(text: HUDPreview.livePartial)
        let lines = inkBands(profile)

        XCTAssertEqual(lines.count, 2, "the body shows \(lines.count) lines")
        for (row, peak) in profile.prefix(4).enumerated() {
            XCTAssertLessThan(peak, 0.1, "row \(row) under the header carries ink \(peak)")
        }
    }

    /// The runs of rows whose ink passes a third of full brightness, each a
    /// line of text: a line's ascenders and descenders are closer together
    /// than two lines are.
    private func inkBands(_ profile: [CGFloat]) -> [ClosedRange<Int>] {
        var bands: [ClosedRange<Int>] = []
        for (row, peak) in profile.enumerated() where peak > 0.3 {
            if let last = bands.last, row - last.upperBound <= 2 {
                bands[bands.count - 1] = last.lowerBound...row
            } else {
                bands.append(row...row)
            }
        }
        return bands
    }

    /// The brightest channel of each pixel row of the live body, between the
    /// card's side paddings, at 2x from the header's bottom edge to the card's.
    private func liveBodyInk(text: String) throws -> [CGFloat] {
        let model = HUDPreview.makeModel(state: .live)
        model.liveText = text
        model.material = .black
        model.presence = 1
        model.content = 1
        let size = CGSize(
            width: model.cardSize.width + HUD.shadowPadding * 2,
            height: model.cardSize.height + HUD.shadowPadding * 2
        )
        let view = HUDView(model: model, showsShadow: false, animated: false, actions: HUDPreview.previewActions)
            .padding(HUD.shadowPadding)
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.appearance = NSAppearance(named: .darkAqua)
        let window = OffscreenWindow(size: size, styleMask: [.borderless])
        window.contentView = hosting
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.orderOut(nil)
        }
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width) * 2,
            pixelsHigh: Int(size.height) * 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        bitmap.size = size
        hosting.cacheDisplay(in: NSRect(origin: .zero, size: size), to: bitmap)

        let inset = Int(HUD.shadowPadding) * 2
        let left = inset + Int(HUDState.padding) * 2
        let right = inset + Int(HUDState.liveWidth - HUDState.padding) * 2
        let top = inset + Int(HUDState.headerHeight) * 2
        let bottom = inset + Int(HUDState.liveHeight) * 2
        return try (top..<bottom).map { y in
            try (left..<right).reduce(CGFloat(0)) { peak, x in
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y))
                return max(peak, color.redComponent, color.greenComponent, color.blueComponent)
            }
        }
    }

    func testTheLiveStateIsInTheRenderSet() {
        XCTAssertTrue(HUDPreview.State.allCases.contains(.live))
        XCTAssertEqual(HUDPreview.State.live.rawValue, "live")
        XCTAssertFalse(HUDPreview.livePartial.isEmpty)
    }
}
