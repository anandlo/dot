import AppKit
import DotCore
import SwiftUI
import XCTest

@testable import Dot

/// The chip row when the styles outgrow the card.
///
/// The row is hosted offscreen: no window and no display. The questions are
/// mechanical: does the row keep the 24 point height the card budgets, is it
/// built on a scroll view, is every style in its content, and does each end
/// dissolve what is hidden there and nothing else.
@MainActor
final class HUDRewriteChipRowTests: XCTestCase {
    /// The app's typeface, registered before the first view is built.
    override func setUp() {
        super.setUp()
        FontFixture.register()
    }

    override func tearDown() async throws {
        panels.forEach { $0.orderOut(nil) }
        panels = []
        try await super.tearDown()
    }

    private var panels: [OffscreenHUDPanel] = []

    /// The card's content width: 560 minus the 16 point padding on each side.
    private let available: CGFloat = HUDState.transcriptWidth - HUDTheme.padding * 2

    /// The longest row the catalogue allows: every shipped style and six
    /// custom ones at the title cap.
    private func twelveStyles() -> [RewriteStyle] {
        let custom = (0 ..< 6).map { index in
            RewriteStyle(
                CustomRewriteStyle(
                    id: "custom-\(index)",
                    title: String(repeating: "W", count: CustomRewriteStyle.maximumTitleLength),
                    instruction: "Rewrite."
                )
            )
        }
        return RewriteStyle.builtIns + custom
    }

    /// A row of seven short styles: the five shipped ones and two custom labels.
    private func shortStyles() -> [RewriteStyle] {
        let custom = [
            CustomRewriteStyle(id: "haiku", title: "Haiku", instruction: "Rewrite as a haiku."),
            CustomRewriteStyle(id: "email", title: "Email", instruction: "Rewrite for email."),
        ]
        return RewriteStyle.builtIns + custom.map(RewriteStyle.init)
    }

    private func host(
        _ styles: [RewriteStyle],
        height: CGFloat = HUDRewriteLayout.chipHeight,
        activeStyleID: String? = nil,
        isStreaming: Bool = false,
        time: Double = 1.1,
        versions: [RewriteVersion] = [],
        selectedVersionID: Int = 0,
        onRerun: (() -> Void)? = nil,
        rowWidth: CGFloat? = nil,
        drawsEdgeFades: Bool = true,
        reduceMotion: Bool = true,
        onSelect: @escaping (RewriteStyle) -> Void = { _ in }
    ) -> NSHostingView<AnyView> {
        let width = rowWidth ?? available
        let row = RewriteChipRow(
            choices: styles,
            activeStyleID: activeStyleID,
            isStreaming: isStreaming,
            reduceMotion: reduceMotion,
            time: time,
            versions: versions,
            selectedVersionID: selectedVersionID,
            drawsEdgeFades: drawsEdgeFades,
            onSelect: onSelect,
            onRerun: onRerun
        )
        .frame(width: width)
        let host = NSHostingView(rootView: AnyView(row))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// A hosted row once its rail has reported its geometry.
    ///
    /// The fades follow the scroll view's own bounds, which it has after the
    /// first layout. The run loop is pumped here and no window is ordered
    /// anywhere: AppKit then leaves the rail's document unsized and the fades go
    /// by the measured widths, as they do in the still renderer.
    private func settledHost(
        _ styles: [RewriteStyle],
        activeStyleID: String? = nil,
        isStreaming: Bool = false,
        time: Double = 1.1,
        versions: [RewriteVersion] = [],
        selectedVersionID: Int = 0,
        onRerun: (() -> Void)? = nil,
        rowWidth: CGFloat? = nil,
        drawsEdgeFades: Bool = true,
        reduceMotion: Bool = true
    ) -> NSHostingView<AnyView> {
        let host = host(
            styles,
            activeStyleID: activeStyleID,
            isStreaming: isStreaming,
            time: time,
            versions: versions,
            selectedVersionID: selectedVersionID,
            onRerun: onRerun,
            rowWidth: rowWidth,
            drawsEdgeFades: drawsEdgeFades,
            reduceMotion: reduceMotion
        )
        for _ in 0 ..< 3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// A row in a panel off every display, scrolled to a distance from its
    /// start or from the end its laid-out document really has.
    private func railRow(
        _ styles: [RewriteStyle],
        scrolledTo start: CGFloat? = nil,
        fromEnd end: CGFloat? = nil,
        done: Bool = false,
        fades: Bool = true,
        reduceMotion: Bool = true
    ) throws -> NSBitmapImageRep {
        let host = try railHost(
            styles, scrolledTo: start, fromEnd: end, done: done, fades: fades, reduceMotion: reduceMotion
        )
        return try XCTUnwrap(bitmap(of: host), "the row could not be drawn")
    }

    /// The row ``railRow(_:scrolledTo:fromEnd:done:fades:reduceMotion:)`` draws,
    /// still in its panel.
    private func railHost(
        _ styles: [RewriteStyle],
        scrolledTo start: CGFloat? = nil,
        fromEnd end: CGFloat? = nil,
        done: Bool = false,
        fades: Bool = true,
        reduceMotion: Bool = true,
        onSelect: @escaping (RewriteStyle) -> Void = { _ in }
    ) throws -> NSHostingView<AnyView> {
        let host = host(
            styles,
            versions: done ? doneVersions() : [],
            selectedVersionID: done ? 1 : 0,
            onRerun: done ? {} : nil,
            drawsEdgeFades: fades,
            reduceMotion: reduceMotion,
            onSelect: onSelect
        )
        let panel = OffscreenHUDPanel(size: host.frame.size)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.contentView = host
        panel.orderFrontRegardless()
        panels.append(panel)
        for _ in 0 ..< 3 {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        let scroll = try XCTUnwrap(scrollView(in: host))
        let last = (scroll.documentView?.frame.width ?? 0) - scroll.contentView.bounds.width
        if let x = start ?? end.map({ last - $0 }) {
            try scrollRow(host, toContentX: x)
            XCTAssertEqual(
                scroll.contentView.bounds.minX, x, accuracy: 0.6,
                "the rail did not scroll to \(x)"
            )
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
        }
        return host
    }

    private func scrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let scroll = view as? NSScrollView { return scroll }
        for sub in view.subviews {
            if let found = scrollView(in: sub) { return found }
        }
        return nil
    }

    /// Scrolls the row so a style past the first screen starts inside the
    /// viewport, which is how a frame of the long labels is taken.
    private func scrollRow(_ host: NSView, styles: [RewriteStyle], toStyleAt index: Int) throws {
        let before = RewriteChipMetrics.rowWidth(Array(styles.prefix(index).map(\.title)))
        let target = max(0, before + (index > 0 ? HUDRewriteLayout.chipGap : 0) - 8)
        try scrollRow(host, toContentX: target)
    }

    /// Scrolls the row's styles to a content offset, in points.
    private func scrollRow(_ host: NSView, toContentX x: CGFloat) throws {
        let scroll = try XCTUnwrap(scrollView(in: host), "the row has no scroll view")
        scroll.contentView.scroll(to: NSPoint(x: max(0, x), y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        host.layoutSubtreeIfNeeded()
    }

    /// The row's pixels at the two pixels per point its assertions are written
    /// against, whatever scale the display the suite runs on has: a rep AppKit
    /// makes for the window comes back at the display's own scale, which is one
    /// pixel per point on a display that is not Retina.
    private func bitmap(of host: NSView) -> NSBitmapImageRep? {
        bitmap(of: host, scale: 2)
    }

    /// A view's pixels at a chosen scale, for a frame a reviewer will open.
    private func bitmap(of view: NSView, scale: Int) -> NSBitmapImageRep? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width) * scale,
            pixelsHigh: Int(view.bounds.height) * scale,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    // MARK: - Fixtures and frames

    /// Where the row's frames are written, at two pixels per point.
    ///
    /// `DOT_HUD_FRAMES_DIR` keeps them somewhere a reviewer will look; a run
    /// without it gets its own directory under the system's temporary one.
    private static let evidence: URL = {
        if let override = ProcessInfo.processInfo.environment["DOT_HUD_FRAMES_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("dot-chip-row-frames-\(UUID().uuidString)", isDirectory: true)
    }()

    private func write(_ bitmap: NSBitmapImageRep, named name: String) throws {
        try FileManager.default.createDirectory(
            at: Self.evidence,
            withIntermediateDirectories: true
        )
        let url = Self.evidence.appendingPathComponent("\(name).png")
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: url, options: .atomic)
        print("HUDRewriteChipRowTests frame: \(url.path)")
    }

    /// A row that has produced a version: the selected chip, the rerun control
    /// and a count on the chip that ran.
    private func doneVersions() -> [RewriteVersion] {
        [
            RewriteVersion.original(text: "The words the styles were offered for."),
            RewriteVersion(
                id: 1,
                origin: .style(RewriteStyle.concise.id),
                title: RewriteStyle.concise.title,
                text: "The words, tightened.",
                ordinal: 1
            ),
        ]
    }

    /// The longest labels the catalogue allows, in the scripts a person writes.
    ///
    /// A chip is measured with the font it is drawn in, so a title the system
    /// font falls back for is the case that can outgrow the row without any
    /// Latin label showing it.
    private func longAndNonLatinStyles() -> [RewriteStyle] {
        let customs = [
            CustomRewriteStyle(
                id: "custom-long",
                title: "Zusammenfassung für Mail",
                instruction: "Rewrite."
            ),
            CustomRewriteStyle(id: "custom-ja", title: "正式な文体で要約", instruction: "Rewrite."),
            CustomRewriteStyle(id: "custom-zh", title: "正式书面语改写", instruction: "Rewrite."),
            CustomRewriteStyle(id: "custom-ar", title: "أسلوب رسمي", instruction: "Rewrite."),
            CustomRewriteStyle(id: "custom-ko", title: "공식적인 문체", instruction: "Rewrite."),
            CustomRewriteStyle(id: "custom-el", title: "Επίσημο ύφος", instruction: "Rewrite."),
        ]
        return RewriteStyle.builtIns + customs.map(RewriteStyle.init)
    }

    /// How many pixels two frames of the same size disagree about.
    private func differingPixels(_ first: NSBitmapImageRep, _ second: NSBitmapImageRep) -> Int {
        guard first.pixelsWide == second.pixelsWide, first.pixelsHigh == second.pixelsHigh else {
            return first.pixelsWide * first.pixelsHigh
        }
        var count = 0
        for y in 0 ..< first.pixelsHigh {
            for x in 0 ..< first.pixelsWide {
                guard let one = first.colorAt(x: x, y: y), let two = second.colorAt(x: x, y: y) else {
                    continue
                }
                let delta = abs(one.redComponent - two.redComponent)
                    + abs(one.greenComponent - two.greenComponent)
                    + abs(one.blueComponent - two.blueComponent)
                if delta > 0.01 { count += 1 }
            }
        }
        return count
    }

    /// How many pixels two frames disagree about outside one column range.
    ///
    /// It answers whether a change stayed inside the control it belongs to: a
    /// chip whose processing state reached a neighbour, a label or the row's
    /// height fails here even when its own pixels are right.
    private func differingPixels(
        _ first: NSBitmapImageRep,
        _ second: NSBitmapImageRep,
        leavingOut cols: Range<Int>,
        ofWidth width: Int
    ) -> Int {
        guard first.pixelsWide == second.pixelsWide, first.pixelsHigh == second.pixelsHigh else {
            return width * first.pixelsHigh
        }
        var count = 0
        for y in 0 ..< first.pixelsHigh {
            for x in 0 ..< first.pixelsWide where !cols.contains(x) {
                guard let one = first.colorAt(x: x, y: y), let two = second.colorAt(x: x, y: y) else {
                    continue
                }
                let delta = abs(one.redComponent - two.redComponent)
                    + abs(one.greenComponent - two.greenComponent)
                    + abs(one.blueComponent - two.blueComponent)
                if delta > 0.01 { count += 1 }
            }
        }
        return count
    }

    /// The box the brightest ink of a rectangle covers.
    ///
    /// The label is the brightest thing in a chip, whatever colour it is drawn
    /// in, so the box of everything above a third of the way to white is the
    /// box of the name.
    private func inkBounds(
        in rows: Range<Int>,
        cols: Range<Int>,
        of bitmap: NSBitmapImageRep
    ) -> (rows: Range<Int>, cols: Range<Int>)? {
        var minRow = bitmap.pixelsHigh
        var maxRow = -1
        var minCol = bitmap.pixelsWide
        var maxCol = -1
        for y in rows where y >= 0 && y < bitmap.pixelsHigh {
            for x in cols where x >= 0 && x < bitmap.pixelsWide {
                guard let colour = bitmap.colorAt(x: x, y: y) else { continue }
                let luminance = 0.2126 * Double(colour.redComponent)
                    + 0.7152 * Double(colour.greenComponent)
                    + 0.0722 * Double(colour.blueComponent)
                guard luminance > 0.30 else { continue }
                minRow = min(minRow, y)
                maxRow = max(maxRow, y)
                minCol = min(minCol, x)
                maxCol = max(maxCol, x)
            }
        }
        guard maxRow >= 0, maxCol >= 0 else { return nil }
        return (minRow ..< (maxRow + 1), minCol ..< (maxCol + 1))
    }

    /// How many pixels of a rectangle are a strong amber rather than a wash.
    private func brightAmberPixels(
        in rows: Range<Int>,
        cols: Range<Int>,
        of bitmap: NSBitmapImageRep
    ) -> Int {
        var count = 0
        for y in rows where y >= 0 && y < bitmap.pixelsHigh {
            for x in cols where x >= 0 && x < bitmap.pixelsWide {
                guard let colour = bitmap.colorAt(x: x, y: y) else { continue }
                let red = Double(colour.redComponent)
                let green = Double(colour.greenComponent)
                let blue = Double(colour.blueComponent)
                if red > 0.55, red >= green, green >= blue, (red - blue) / red > 0.40 {
                    count += 1
                }
            }
        }
        return count
    }

    /// Non-transparent samples of a row, sampled every other pixel.
    private func inkedPixels(_ rep: NSBitmapImageRep) -> Int {
        var inked = 0
        for x in stride(from: 0, to: rep.pixelsWide, by: 2) {
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2) {
                if let colour = rep.colorAt(x: x, y: y), colour.alphaComponent > 0.05 {
                    inked += 1
                }
            }
        }
        return inked
    }

    /// The strongest alpha in a column range of the row's whole height.
    ///
    /// The mask takes the content away rather than painting over it, so an
    /// alpha of zero is the only reading that means "nothing of the chip is
    /// drawn here". A single surviving pixel of a glyph fails it.
    private func strongestInk(
        _ bitmap: NSBitmapImageRep,
        from start: CGFloat,
        to end: CGFloat,
        scale: CGFloat
    ) -> CGFloat {
        var strongest: CGFloat = 0
        var points = start
        while points <= end {
            let x = min(max(Int((points * scale).rounded()), 0), bitmap.pixelsWide - 1)
            for y in 0 ..< bitmap.pixelsHigh {
                strongest = max(strongest, bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0)
            }
            points += 0.5
        }
        return strongest
    }

    // MARK: - The row's width

    func testTheShippedChipsFitTheRailAndSevenStylesDoNot() {
        let shipped = RewriteStyle.builtIns
        XCTAssertEqual(
            shipped.map(\.title),
            ["Agent prompt", "Concise", "Professional", "Casual", "Gen Z"]
        )
        let rail = RewriteChipRow.railViewport(rowWidth: available, showsRerun: false)
        XCTAssertLessThanOrEqual(
            RewriteChipRow.contentWidth(for: shipped),
            rail.maxX - rail.minX,
            "the five shipped chips need scrolling in a row without a version"
        )
        let short = shortStyles()
        XCTAssertEqual(short.count, 7)
        XCTAssertLessThanOrEqual(RewriteChipRow.contentWidth(for: short), available)
        XCTAssertGreaterThan(
            RewriteChipRow.contentWidth(for: short),
            rail.maxX - rail.minX,
            "seven styles fit only if the original and the arrows took no room"
        )
    }

    /// Six custom labels at the 24 character cap alone are wider than the card.
    func testSixMaximumLengthCustomLabelsOverflowTheCard() {
        let customs = twelveStyles().suffix(6)
        XCTAssertEqual(customs.count, 6)
        XCTAssertTrue(customs.allSatisfy { $0.title.count == 24 })
        let needed = RewriteChipMetrics.rowWidth(customs.map(\.title))
        XCTAssertGreaterThan(
            needed,
            available,
            "six 24-character labels need \(needed) pt of a \(available) pt card"
        )
    }

    func testTheRailsContentIsEveryStyleAndOneGapAtEachEnd() {
        let styles = twelveStyles()
        XCTAssertEqual(
            RewriteChipRow.contentWidth(for: styles),
            RewriteChipMetrics.rowWidth(styles.map(\.title)) + 2 * HUDRewriteLayout.chipGap,
            accuracy: 0.5
        )
    }

    // MARK: - The real row, offscreen

    func testTheRowKeepsItsHeightAndIsScrollable() throws {
        let host = host(twelveStyles())
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(
            host.fittingSize.height,
            HUDRewriteLayout.chipHeight,
            accuracy: 1,
            "the scroll row spent the card's height"
        )
        XCTAssertNotNil(
            scrollView(in: host),
            "the chip row is not built on a scroll view, so a twelfth style would clip"
        )
    }

    func testTheFullRowRendersOffscreenWithInk() throws {
        let host = host(twelveStyles())
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(bitmap(of: host), "the row could not be drawn offscreen")
        XCTAssertEqual(bitmap.pixelsWide, Int(available * 2), "the row was not drawn at its width")
        XCTAssertEqual(
            bitmap.pixelsHigh,
            Int(HUDRewriteLayout.chipHeight * 2),
            "the row was drawn taller than one chip line"
        )

        var inked = 0
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
                if let colour = bitmap.colorAt(x: x, y: y), colour.alphaComponent > 0.05 {
                    inked += 1
                }
            }
        }
        XCTAssertGreaterThan(inked, 200, "the rendered row is blank")
    }

    /// A running chip keeps its name and says it is the one working.
    ///
    /// The chip that is arriving draws its own name in place, at the same width
    /// and the same height, and answers the click it already had. What changes
    /// is its colour: the card's amber label on a breathing amber outline. The
    /// row is compared pixel for pixel, so a label that was shortened, moved or
    /// replaced by dots fails here, and a change that spilled onto a neighbour
    /// fails too.
    func testTheRunningChipDrawsItsNameAndItsProcessingState() throws {
        let idle = try XCTUnwrap(bitmap(of: settledHost(RewriteStyle.builtIns)))
        let running = try XCTUnwrap(bitmap(of: settledHost(
            RewriteStyle.builtIns,
            activeStyleID: RewriteStyle.concise.id,
            isStreaming: true
        )))
        XCTAssertGreaterThan(
            inkedPixels(idle),
            200,
            "the row is blank, so the comparison proves nothing"
        )
        XCTAssertEqual(idle.pixelsWide, running.pixelsWide, "the row changed width")
        XCTAssertEqual(idle.pixelsHigh, running.pixelsHigh, "the row changed height")

        // The running chip is the second style in the scrolling content, one
        // gap after the first. The row is hosted on its own, so its leading
        // edge is the host's zero: the card's horizontal padding is applied
        // outside this view and is not part of this frame. The pinned controls
        // come from the row's own arithmetic rather than from a copy of it.
        let leading = RewriteChipRow.railViewport(rowWidth: available, showsRerun: false).minX
            + HUDRewriteLayout.chipGap
            + RewriteChipMetrics.chipWidth(RewriteStyle.builtIns[0].title)
            + HUDRewriteLayout.chipGap
        let chipLeft = Int((leading * 2).rounded())
        let chipRight = Int(((leading + RewriteChipMetrics.chipWidth(
            RewriteStyle.builtIns[1].title
        )) * 2).rounded())
        let chip = chipLeft ..< chipRight
        let inner = (chipLeft + 4) ..< (chipRight - 4)
        let rows = 0 ..< running.pixelsHigh

        // The name is measured in both frames. The rect is arithmetic, so it is
        // pinned to the drawn chip first: the capsule's fill is the first ink
        // before the name and its left edge is the chip's own left edge, which
        // is why the window starts inside the gap and not at the chip. A rect
        // that drifted onto a neighbour fails here rather than satisfying every
        // comparison below and proving nothing.
        let idleLabel = try XCTUnwrap(
            inkBounds(in: rows, cols: inner, of: idle),
            "the style's name is not drawn at all"
        )
        let capsuleLeft = try XCTUnwrap(
            inkBounds(in: rows, cols: (chipLeft - 6) ..< (chipRight - 4), of: idle)?
                .cols.lowerBound,
            "no chip is drawn where the running one is measured"
        )
        XCTAssertEqual(
            capsuleLeft,
            chipLeft,
            accuracy: 2,
            "the measured chip rect is not where the row draws the chip"
        )
        let runningLabel = try XCTUnwrap(
            inkBounds(in: rows, cols: inner, of: running),
            "the running chip draws no name"
        )
        // The name is the same glyphs in the same place: the ink covers the
        // same box whether the chip is idle or running, so the processing state
        // changed its colour and not its words.
        XCTAssertEqual(
            runningLabel.cols.lowerBound,
            idleLabel.cols.lowerBound,
            accuracy: 2,
            "the running chip's name moved"
        )
        XCTAssertEqual(
            runningLabel.cols.upperBound,
            idleLabel.cols.upperBound,
            accuracy: 2,
            "the running chip's name is a different width"
        )
        XCTAssertEqual(
            runningLabel.rows.lowerBound,
            idleLabel.rows.lowerBound,
            accuracy: 2,
            "the running chip's name is a different height"
        )
        XCTAssertEqual(
            runningLabel.rows.upperBound,
            idleLabel.rows.upperBound,
            accuracy: 2,
            "the running chip's name is a different height"
        )

        // The amber is the running chip's, and the card's other labels keep
        // theirs.
        XCTAssertGreaterThan(
            brightAmberPixels(in: rows, cols: chip, of: running),
            40,
            "the running chip is not drawn in the card's amber"
        )
        XCTAssertEqual(
            brightAmberPixels(in: rows, cols: chip, of: idle),
            0,
            "an idle chip is drawn in the card's amber"
        )
        try write(idle, named: "evidence-running-chip-idle")
        try write(running, named: "evidence-running-chip-live")
        let outside = differingPixels(
            idle,
            running,
            leavingOut: chip,
            ofWidth: idle.pixelsWide
        )
        XCTAssertEqual(
            outside,
            0,
            "the processing state changed \(outside) pixels outside the running chip"
        )
    }

    // MARK: - The ends of the rail

    /// The opacity the mask leaves at each half point of a strip, read as what
    /// the row draws there against the same row without its fades.
    private func maskOpacity(
        _ row: NSBitmapImageRep,
        control: NSBitmapImageRep,
        from start: CGFloat,
        to end: CGFloat
    ) -> [Double] {
        func ink(_ bitmap: NSBitmapImageRep, _ x: Int) -> Double {
            (0 ..< bitmap.pixelsHigh).reduce(0) {
                $0 + Double(bitmap.colorAt(x: x, y: $1)?.alphaComponent ?? 0)
            }
        }
        return (Int((start * 2).rounded()) ..< Int((end * 2).rounded())).compactMap { x in
            let whole = ink(control, x)
            return whole > 0.5 ? ink(row, x) / whole : nil
        }
    }

    /// An offset at which both ends of the rail cut through a chip, with the
    /// whole of each fade over that chip.
    private func offsetCuttingBothEnds(_ styles: [RewriteStyle], viewport: CGFloat) throws -> CGFloat {
        var x = HUDRewriteLayout.chipGap
        var chips: [ClosedRange<CGFloat>] = []
        for style in styles {
            let width = RewriteChipMetrics.chipWidth(style.title)
            chips.append(x ... (x + width))
            x += width + HUDRewriteLayout.chipGap
        }
        let fade = HUDRewriteLayout.chipEdgeFadeWidth
        let last = RewriteChipRow.contentWidth(for: styles) - viewport
        func covered(_ from: CGFloat, _ to: CGFloat) -> Bool {
            chips.contains { $0.lowerBound <= from - 14 && $0.upperBound >= to + 14 }
        }
        return try XCTUnwrap(
            stride(from: fade, to: last - fade, by: 1).first {
                covered($0, $0 + fade) && covered($0 + viewport - fade, $0 + viewport)
            },
            "no offset cuts a chip at both ends"
        )
    }

    /// The laid-out rail is clipped where the original ends and where the
    /// next-version button begins, so nothing is reserved between them.
    func testTheRailReachesBothPinnedControls() throws {
        for rerun in [false, true] {
            let host = settledHost(
                twelveStyles(),
                versions: rerun ? doneVersions() : [],
                selectedVersionID: rerun ? 1 : 0,
                onRerun: rerun ? {} : nil
            )
            let scroll = try XCTUnwrap(scrollView(in: host))
            let clip = scroll.convert(scroll.bounds, to: host)
            let rail = RewriteChipRow.railViewport(rowWidth: available, showsRerun: rerun)
            XCTAssertEqual(clip.minX, rail.minX, accuracy: 1)
            XCTAssertEqual(clip.maxX, rail.maxX, accuracy: 1)
            let trailing = HUDRewriteLayout.versionArrowWidth * (rerun ? 2 : 1)
                + (rerun ? HUDRewriteLayout.chipGap : 0)
            XCTAssertEqual(rail.maxX, available - trailing, accuracy: 0.5)
        }
    }

    /// Scrolled to its end, the row ends on its last chip: whole, one gap from
    /// the next-version button, with nothing drawn or reserved in between.
    func testTheLastChipRestsBesideTheNextButton() throws {
        let styles = shortStyles()
        let rail = RewriteChipRow.railViewport(rowWidth: available, showsRerun: true)
        XCTAssertGreaterThan(
            RewriteChipRow.contentWidth(for: styles),
            rail.maxX - rail.minX + HUDRewriteLayout.chipEdgeFadeWidth,
            "the fixture does not scroll"
        )
        let drawn = try railRow(styles, fromEnd: 0, done: true)
        try write(drawn, named: "rail-at-its-end")
        let gap = HUDRewriteLayout.chipGap
        XCTAssertLessThan(
            strongestInk(drawn, from: rail.maxX - gap + 0.5, to: rail.maxX - 0.5, scale: 2), 0.01,
            "something is drawn between the last chip and the next-version button"
        )
        XCTAssertGreaterThan(
            strongestInk(drawn, from: rail.maxX - gap - 1.5, to: rail.maxX - gap - 1, scale: 2), 0.03,
            "the last chip does not reach the gap before the next-version button"
        )
        let whole = maskOpacity(
            drawn, control: try railRow(styles, fromEnd: 0, done: true, fades: false),
            from: rail.maxX - HUDRewriteLayout.chipEdgeFadeWidth, to: rail.maxX - gap
        )
        XCTAssertGreaterThan(whole.count, 40)
        XCTAssertGreaterThan(whole.min() ?? 0, 0.97, "the last chip is faded although nothing follows it")
    }

    /// In the middle of a long row both ends dissolve the chip they cut, the
    /// same way, without an edge anywhere.
    func testBothEndsDissolveTheChipTheyCut() throws {
        let styles = twelveStyles()
        let rail = RewriteChipRow.railViewport(rowWidth: available, showsRerun: false)
        let offset = try offsetCuttingBothEnds(styles, viewport: rail.maxX - rail.minX)
        let drawn = try railRow(styles, scrolledTo: offset)
        let control = try railRow(styles, scrolledTo: offset, fades: false)
        try write(drawn, named: "rail-both-ends")
        try write(control, named: "rail-both-ends-control")
        let width = HUDRewriteLayout.chipEdgeFadeWidth
        let leading = maskOpacity(drawn, control: control, from: rail.minX, to: rail.minX + width)
        let trailing = Array(
            maskOpacity(drawn, control: control, from: rail.maxX - width, to: rail.maxX).reversed()
        )
        for (name, ramp) in [("leading", leading), ("trailing", trailing)] {
            XCTAssertEqual(ramp.count, Int(width * 2), "the control has no ink under the \(name) fade")
            guard ramp.count == Int(width * 2) else { continue }
            XCTAssertLessThan(ramp[0], 0.05, "the \(name) end cuts its chip")
            XCTAssertGreaterThan(ramp[ramp.count - 2], 0.95, "the \(name) fade ends in a step")
            let steps = zip(ramp.dropFirst(), ramp).map { $0 - $1 }
            XCTAssertLessThan(steps.max() ?? 1, 0.15, "the \(name) fade has an edge in it")
            XCTAssertGreaterThan(steps.min() ?? -1, -0.10, "the \(name) fade is not one way")
        }
        for (one, two) in zip(leading, trailing) {
            XCTAssertEqual(one, two, accuracy: 0.10, "the two ends do not fade alike")
        }
        let between = maskOpacity(drawn, control: control, from: rail.minX + width, to: rail.maxX - width)
        XCTAssertGreaterThan(between.min() ?? 0, 0.97, "the fades reach past their width")
    }

    /// A row at rest at its start draws its first chip whole.
    func testTheStartOfTheRowIsNotFaded() throws {
        let rail = RewriteChipRow.railViewport(rowWidth: available, showsRerun: false)
        let drawn = try railRow(twelveStyles())
        let control = try railRow(twelveStyles(), fades: false)
        let start = maskOpacity(
            drawn, control: control,
            from: rail.minX, to: rail.minX + HUDRewriteLayout.chipEdgeFadeWidth
        )
        XCTAssertGreaterThan(start.count, 40)
        XCTAssertGreaterThan(start.min() ?? 0, 0.97)
    }

    /// A row whose styles all fit is drawn as if it had no fades.
    func testARowThatFitsHasNoFade() throws {
        let drawn = try railRow(RewriteStyle.builtIns)
        let control = try railRow(RewriteStyle.builtIns, fades: false)
        XCTAssertGreaterThan(inkedPixels(control), 200)
        XCTAssertEqual(differingPixels(drawn, control), 0)
    }

    /// However little of a chip is hidden, no line cuts it: the row is scrolled
    /// point by point off its start, and off its end, and the ink at the clip
    /// stays below what an eye can follow.
    func testNoChipIsEverCutByALine() throws {
        let styles = shortStyles()
        let rail = RewriteChipRow.railViewport(rowWidth: available, showsRerun: true)
        for hidden: CGFloat in [1, 3, 6, 7, 9, 12, 18, 26] {
            let left = try railRow(styles, scrolledTo: hidden, done: true)
            XCTAssertLessThan(
                strongestInk(left, from: rail.minX, to: rail.minX + 0.5, scale: 2), 0.03,
                "\(hidden) pt past the start, a chip is cut beside the original"
            )
            let right = try railRow(styles, fromEnd: hidden, done: true)
            XCTAssertLessThan(
                strongestInk(right, from: rail.maxX - 1, to: rail.maxX - 0.5, scale: 2), 0.03,
                "\(hidden) pt before the end, a chip is cut beside the next-version button"
            )
        }
    }

    /// A point of a chip fades steadily as it moves to the clip.
    func testAPointOfAChipFadesSteadilyOnItsWayOut() {
        let gap = HUDRewriteLayout.chipGap
        XCTAssertEqual(RewriteRailMask.opacity(distance: 0, hidden: 0), 1)
        XCTAssertEqual(RewriteRailMask.opacity(distance: 0, hidden: gap), 0, accuracy: 0.001)
        XCTAssertEqual(
            RewriteRailMask.opacity(distance: HUDRewriteLayout.chipEdgeFadeWidth, hidden: 500), 1,
            accuracy: 0.001
        )
        for point in stride(from: gap, through: 120, by: 1) {
            var last = 1.0
            for hidden in stride(from: CGFloat(0), through: point, by: 1) {
                let now = RewriteRailMask.opacity(distance: point - hidden, hidden: hidden)
                XCTAssertLessThanOrEqual(now, last + 0.001, "the point at \(point) pt brightens on its way out")
                XCTAssertLessThan(last - now, 0.30, "the point at \(point) pt drops at \(hidden) pt")
                last = now
            }
            XCTAssertEqual(last, 0, accuracy: 0.001)
        }
    }

    /// A scroll redraws the mask and evaluates neither the row nor a chip.
    func testAScrollEvaluatesNoBodyOfTheRow() throws {
        let host = try railHost(twelveStyles(), reduceMotion: false)
        let scroll = try XCTUnwrap(scrollView(in: host))
        let end = (scroll.documentView?.frame.width ?? 0) - scroll.contentView.bounds.width
        XCTAssertGreaterThan(end, HUDRewriteLayout.chipEdgeFadeWidth * 2)
        FrameLeafProbe.reset()
        FrameLeafProbe.captures = true
        defer { FrameLeafProbe.reset() }
        for step in 1 ... 20 {
            try scrollRow(host, toContentX: end * CGFloat(step) / 20)
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(FrameLeafProbe.railBodies, 0, "a scroll evaluated the row or its chips")
        host.rootView = self.host(shortStyles()).rootView
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(FrameLeafProbe.railBodies, 0, "the probe counts nothing")
    }

    /// A click that just misses a pinned control does not start the style that
    /// has faded out beside it.
    func testAFadedChipBesideAPinnedControlTakesNoClick() throws {
        let styles = twelveStyles()
        let rail = RewriteChipRow.railViewport(rowWidth: available, showsRerun: false)
        let offset = try offsetCuttingBothEnds(styles, viewport: rail.maxX - rail.minX)
        var chosen: [String] = []
        let host = try railHost(styles, scrolledTo: offset) { chosen.append($0.id) }
        let panel = try XCTUnwrap(panels.last)
        func click(_ x: CGFloat) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                panel.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type,
                    location: host.convert(NSPoint(x: x, y: HUDRewriteLayout.chipHeight / 2), to: nil),
                    modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber,
                    context: nil,
                    eventNumber: 1,
                    clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0
                )))
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        for x in [rail.minX + 1, rail.minX + 3, rail.minX + 5, rail.maxX - 5, rail.maxX - 3, rail.maxX - 1] {
            try click(x)
            XCTAssertEqual(chosen, [], "a click at \(x) pt chose a style nobody can see")
            chosen = []
        }
        for x in [rail.minX + 9, rail.maxX - 9] {
            try click(x)
            XCTAssertEqual(chosen.count, 1, "a chip at \(x) pt does not take a click")
            chosen = []
        }
    }

    /// The mask hears about nothing while neither end is near.
    func testAScrollInTheMiddleOfALongRowWritesNothing() {
        let edges = RewriteRailEdges()
        edges.update(hiddenLeading: 100, hiddenTrailing: 300)
        let written = expectation(description: "the edges changed")
        written.isInverted = true
        withObservationTracking {
            _ = (edges.leading, edges.trailing)
        } onChange: {
            written.fulfill()
        }
        edges.update(hiddenLeading: 180, hiddenTrailing: 220)
        wait(for: [written], timeout: 0.05)
        XCTAssertEqual(edges.leading, HUDRewriteLayout.chipEdgeFadeWidth)
    }

    /// A chip shrinks towards the side that is still in sight, by how much of
    /// it has gone, and stands still while it is whole.
    func testAChipRecedesByHowMuchOfItIsHidden() {
        func place(_ minX: CGFloat, _ maxX: CGFloat) -> (scale: CGFloat, anchor: UnitPoint) {
            RewriteChipRecession.place(width: 100, viewport: CGRect(x: minX, y: 0, width: maxX - minX, height: 24))
        }
        XCTAssertEqual(place(-40, 300).scale, 1)
        XCTAssertEqual(place(50, 400).scale, 0.95, accuracy: 0.0001)
        XCTAssertEqual(place(50, 400).anchor, .trailing)
        XCTAssertEqual(place(-300, 50).scale, 0.95, accuracy: 0.0001)
        XCTAssertEqual(place(-300, 50).anchor, .leading)
        XCTAssertEqual(place(400, 700).scale, RewriteChipRecession.smallestScale, accuracy: 0.0001)
        XCTAssertEqual(RewriteChipRecession.place(width: 100, viewport: nil).scale, 1)
    }

    /// The drawn chips recede when AppKit moves the rail, which is how the
    /// island scrolls it, and not under Reduce Motion.
    func testTheDrawnChipsRecedeOnlyWithMotion() throws {
        let styles = twelveStyles()
        let rail = RewriteChipRow.railViewport(rowWidth: available, showsRerun: false)
        let offset = try offsetCuttingBothEnds(styles, viewport: rail.maxX - rail.minX)
        XCTAssertGreaterThan(
            differingPixels(
                try railRow(styles, scrolledTo: offset, fades: false, reduceMotion: false),
                try railRow(styles, scrolledTo: offset, fades: false, reduceMotion: true)
            ),
            200,
            "the chips the ends cut stand still"
        )
    }

    /// The card at nine places of one scroll, for a person to look at.
    func testTheScrollIsDrawnForReview() throws {
        var card = RewriteCard(original: HUDPreview.longTranscript, choices: shortStyles())
        card.versions = doneVersions()
        card.selectedVersionID = 1
        let fixture = cardFixture(card)
        defer { fixture.panel.orderOut(nil) }
        for _ in 0 ..< 3 {
            fixture.host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        let scroll = try XCTUnwrap(HUD.chipRowScrollView(in: fixture.host))
        let end = (scroll.documentView?.frame.width ?? 0) - scroll.contentView.bounds.width
        XCTAssertGreaterThan(end, HUDRewriteLayout.chipEdgeFadeWidth)
        for step in 0 ... 8 {
            scroll.contentView.scroll(to: NSPoint(x: end * CGFloat(step) / 8, y: 0))
            scroll.reflectScrolledClipView(scroll.contentView)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            fixture.host.layoutSubtreeIfNeeded()
            try write(XCTUnwrap(bitmap(of: fixture.host, scale: 2)), named: "scroll-\(step)")
        }
    }

    // MARK: - The row's targets

    /// Every control in the row is a 24 point target.
    func testEveryRowControlIsATwentyFourPointTarget() {
        XCTAssertEqual(HUDRewriteLayout.versionArrowWidth, 24, "a version arrow is not 24 points wide")
        XCTAssertEqual(HUDRewriteLayout.chipHeight, 24, "the row is not 24 points tall")
        XCTAssertEqual(
            HUDTheme.actionSize,
            HUDRewriteLayout.versionArrowWidth,
            "the Stop control in the header is not the size of the row's arrows"
        )
        XCTAssertEqual(
            HUDAction.stopRewrite.label(),
            "Stop rewriting",
            "the Stop control is named something other than what it does"
        )
        XCTAssertGreaterThanOrEqual(
            RewriteChipMetrics.chipWidth("Gen Z"),
            24,
            "the shortest chip is not a 24 point target"
        )
    }

    // MARK: - Long labels and other scripts

    /// The longest labels the catalogue allows, in the scripts the card is used
    /// in, drawn at two pixels per point.
    ///
    /// The row opens on the original, so the labels the catalogue's cap allows
    /// are the ones the fade cuts, and the second frame opens on a non-Latin
    /// version, so a chip is drawn with the glyphs it will be read in.
    func testTheLongestAndNonLatinLabelsRenderInTheRow() throws {
        let styles = longAndNonLatinStyles()
        let long = try XCTUnwrap(
            styles.first { $0.title.count == CustomRewriteStyle.maximumTitleLength }
        )
        XCTAssertGreaterThan(
            RewriteChipMetrics.chipWidth(long.title),
            3 * RewriteChipMetrics.chipWidth("Gen Z"),
            "the longest label is not the widest thing in the row"
        )
        let offered = settledHost(styles)
        let longIndex = RewriteStyle.builtIns.count
        try scrollRow(offered, styles: styles, toStyleAt: longIndex)
        let offeredRow = try XCTUnwrap(bitmap(of: offered), "the row could not be drawn offscreen")
        XCTAssertEqual(
            offeredRow.pixelsWide,
            Int(available * 2),
            "the row was not drawn at two pixels per point"
        )
        XCTAssertEqual(offeredRow.pixelsHigh, Int(HUDRewriteLayout.chipHeight * 2))
        XCTAssertGreaterThan(
            inkedPixels(offeredRow),
            200,
            "the row with the long and non-Latin labels is blank"
        )
        let rail = RewriteChipRow.railViewport(rowWidth: available, showsRerun: false)
        XCTAssertGreaterThan(
            RewriteChipRow.contentWidth(for: styles),
            rail.maxX - rail.minX,
            "the longest labels fit the row, so the fixture shows nothing"
        )
        try write(offeredRow, named: "chip-row-long-nonlatin")

        var card = RewriteCard(original: HUDPreview.longTranscript, choices: styles)
        let japanese = try XCTUnwrap(styles.first { $0.id == "custom-ja" })
        card.versions = [
            RewriteVersion.original(text: card.original),
            RewriteVersion(
                id: 1,
                origin: .style(japanese.id),
                title: japanese.title,
                text: HUDPreview.rewrite,
                ordinal: 1
            ),
        ]
        card.selectedVersionID = 1
        let selected = settledHost(
            styles,
            versions: card.versions,
            selectedVersionID: 1,
            onRerun: {}
        )
        try scrollRow(selected, styles: styles, toStyleAt: longIndex)
        let chosen = try XCTUnwrap(bitmap(of: selected), "the selected row could not be drawn")
        XCTAssertGreaterThan(
            differingPixels(offeredRow, chosen),
            200,
            "the selected version is not drawn as a selection"
        )
        try write(chosen, named: "chip-row-long-nonlatin-selected")
        XCTAssertLessThan(
            strongestInk(offeredRow, from: rail.maxX - 1, to: rail.maxX - 0.5, scale: 2), 0.03,
            "a still drawn without a window ends at a wall"
        )
    }

    // MARK: - The keyboard
    func testTheArrowKeysReachTheLastChipAndStopThere() {
        var focus = RewriteChipFocus()
        focus.update(ids: ["a", "b", "c"])
        XCTAssertEqual(focus.target, "a")
        XCTAssertEqual(focus.move(.right), "b")
        XCTAssertEqual(focus.move(.right), "c")
        XCTAssertEqual(focus.move(.right), "c", "the focus moved past the last chip")
        XCTAssertEqual(focus.move(.left), "b")
        XCTAssertEqual(focus.move(.left), "a")
        XCTAssertEqual(focus.move(.left), "a", "the focus moved past the first chip")
        XCTAssertNil(focus.move(.up), "a vertical key is not a scroll")
        XCTAssertEqual(focus.target, "a")
    }

    func testTheArrowKeysReachTheLastStyle() {
        let ids = twelveStyles().map(\.id)
        var focus = RewriteChipFocus()
        focus.update(ids: ids)
        for _ in 1 ..< ids.count {
            _ = focus.move(.right)
        }
        XCTAssertEqual(focus.target, ids.last, "the keyboard cannot reach the last style")
        XCTAssertEqual(focus.move(.right), ids.last)
    }

    func testTheFocusStaysInsideAShorterRow() {
        var focus = RewriteChipFocus()
        focus.update(ids: ["a", "b", "c"])
        _ = focus.move(.right)
        _ = focus.move(.right)
        focus.update(ids: ["a"])
        XCTAssertEqual(focus.target, "a", "a shorter row left the focus outside it")
    }

    func testAnEmptyRowHasNoTarget() {
        var focus = RewriteChipFocus()
        XCTAssertNil(focus.target)
        XCTAssertNil(focus.move(.right))
        focus.update(ids: [])
        XCTAssertNil(focus.target)
    }

    // MARK: - The rail on the card

    /// A whole card with the style rail in it, off every display.
    ///
    /// The wheel is read in a band of the card the island computes from the
    /// card's frame, not from the view tree, because the panel floats over
    /// another application, so AppKit never hit-tests the chip row there. This
    /// fixture is what says the band and the row agree.
    private func cardFixture(
        _ styles: [RewriteStyle],
        original: String = "The words the styles were offered for, one line of them."
    ) -> (panel: OffscreenHUDPanel, host: HUDHostingView, card: RewriteCard, size: CGSize) {
        cardFixture(RewriteCard(original: original, choices: styles))
    }

    /// The card a prepared layer draws, off every display.
    private func cardFixture(
        _ card: RewriteCard
    ) -> (panel: OffscreenHUDPanel, host: HUDHostingView, card: RewriteCard, size: CGSize) {
        let size = HUD.transcriptSize(text: card.original, rewrite: card)
        let model = HUDModel()
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.cardSize = size
        model.mode = .transcript(text: card.original, delivery: .copied, elapsed: "0:04")
        model.rewrite = card

        let root = AnyView(
            HUDView(
                model: model,
                showsShadow: false,
                animated: false,
                actions: HUDActions()
            )
            .frame(width: size.width, height: size.height)
        )

        let panel = OffscreenHUDPanel(size: size)
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.ignoresMouseEvents = false

        let host = HUDHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        panel.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        return (panel, host, card, size)
    }

    /// A rectangle in a view whose y axis runs from the bottom up.
    ///
    /// The island's geometry is measured in AppKit's screen coordinates, from
    /// the bottom of the card up; a hosting view is flipped. The two only meet
    /// after the rectangle is turned over.
    private func bottomUp(_ rect: CGRect, in view: NSView) -> CGRect {
        guard view.isFlipped else { return rect }
        return CGRect(
            x: rect.minX,
            y: view.bounds.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// The styles as the card lays them out, once the row has measured itself.
    private func settledCardFixture(
        _ styles: [RewriteStyle],
        original: String = "The words the styles were offered for, one line of them."
    ) -> (panel: OffscreenHUDPanel, host: HUDHostingView, card: RewriteCard, size: CGSize) {
        let fixture = cardFixture(styles, original: original)
        for _ in 0 ..< 3 {
            fixture.host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        fixture.host.layoutSubtreeIfNeeded()
        return fixture
    }

    /// The rail is found by the island's own lookup, not by the test's.
    func testTheIslandFindsTheStyleRailAndNotTheTranscript() throws {
        let fixture = settledCardFixture(twelveStyles(), original: HUDPreview.longTranscript)
        defer { fixture.panel.orderOut(nil) }

        let rail = try XCTUnwrap(
            HUD.chipRowScrollView(in: fixture.host),
            "the island did not find the style rail in the card"
        )
        XCTAssertLessThanOrEqual(
            rail.frame.height,
            HUD.maximumRailHeight,
            "the rail is taller than one chip line"
        )
        XCTAssertEqual(rail.frame.height, HUDRewriteLayout.chipHeight, accuracy: 0.5)

        let document = try XCTUnwrap(rail.documentView)
        XCTAssertGreaterThan(
            document.frame.width,
            rail.contentView.bounds.width,
            "twelve styles fit in the rail without scrolling"
        )

        // The transcript body is the other scroll view: it is taller than one
        // chip line and it is never the rail.
        let body = try XCTUnwrap(
            HUD.transcriptScrollView(in: fixture.host),
            "the card has no transcript body scroll view"
        )
        XCTAssertFalse(body === rail, "the island read the transcript as the rail")
        XCTAssertGreaterThan(body.frame.height, HUD.maximumRailHeight)
    }

    /// The band the island reads the wheel in is where the row is drawn, from
    /// the card's bottom edge to the chips' top, and it starts after the
    /// previous-version arrow and ends before the next one.
    func testTheRailBandCoversTheDrawnChipsAndNotTheArrows() throws {
        let fixture = settledCardFixture(twelveStyles())
        defer { fixture.panel.orderOut(nil) }

        let cardFrame = CGRect(origin: .zero, size: fixture.size)
        let band = HUD.rewriteChipRowFrame(cardFrame: cardFrame, card: fixture.card)
        XCTAssertFalse(band.isEmpty, "the card draws no band for its chips")
        XCTAssertEqual(band.height, HUDRewriteLayout.chipHeight, accuracy: 0.001)

        // The band is the bottom padding above the card's edge, whichever way
        // the hosting view measures its y axis.
        let fromCardEdge = min(band.minY - cardFrame.minY, cardFrame.maxY - band.maxY)
        XCTAssertEqual(
            fromCardEdge,
            HUDState.verticalPadding,
            accuracy: 0.001,
            "the band does not start at the card's own padding"
        )

        // The band is measured from the bottom of the card up, the way the
        // card itself is drawn; the hosting view may measure its y the other
        // way, so the row's frame is turned the same way before they meet.
        let rail = try XCTUnwrap(HUD.chipRowScrollView(in: fixture.host))
        let railRect = bottomUp(
            rail.convert(rail.bounds, to: fixture.host),
            in: fixture.host
        )
        XCTAssertGreaterThanOrEqual(
            railRect.minX,
            band.minX - 0.5,
            "the chips start left of the band"
        )
        XCTAssertLessThanOrEqual(
            railRect.maxX,
            band.maxX + 0.5,
            "the chips run under the band's trailing edge"
        )
        XCTAssertGreaterThanOrEqual(
            railRect.minY,
            band.minY - 0.5,
            "the chips are drawn below the band"
        )
        XCTAssertLessThanOrEqual(
            railRect.maxY,
            band.maxY + 0.5,
            "the chips are drawn above the band"
        )

        // The two arrows are controls, and a scroll over one of them is not a
        // scroll of the chips.
        let arrow = HUDRewriteLayout.versionArrowWidth
        XCTAssertGreaterThanOrEqual(
            band.minX,
            cardFrame.minX + HUDTheme.padding + arrow,
            "the band starts on the previous-version arrow"
        )
        XCTAssertLessThanOrEqual(
            band.maxX,
            cardFrame.maxX - HUDTheme.padding - arrow,
            "the band reaches the next-version arrow"
        )
    }

    /// A card without chips has no band, and a note line above the chips does
    /// not move it: the layer is drawn from the bottom of the card up, so the
    /// row is always the same 24 points above the card's padding.
    func testTheBandIsEmptyWithoutChipsAndDoesNotMoveUnderANote() throws {
        let plain = RewriteCard(original: "Words.", choices: twelveStyles())
        let noted = RewriteCard(
            original: "Words.",
            choices: twelveStyles(),
            note: "This version is on the clipboard."
        )

        let cardFrame = CGRect(x: 120, y: 300, width: 560, height: 274)
        let plainBand = HUD.rewriteChipRowFrame(cardFrame: cardFrame, card: plain)
        let notedBand = HUD.rewriteChipRowFrame(
            cardFrame: CGRect(x: 120, y: 300, width: 560, height: 291),
            card: noted
        )
        XCTAssertEqual(notedBand.minY, plainBand.minY, accuracy: 0.001, "the note moved the chips")
        XCTAssertEqual(notedBand.width, plainBand.width, accuracy: 0.001)

        XCTAssertTrue(
            HUD.rewriteChipRowFrame(cardFrame: cardFrame, card: nil).isEmpty,
            "a plain transcript has a chip band"
        )
        XCTAssertTrue(
            HUD.rewriteChipRowFrame(
                cardFrame: CGRect(x: 0, y: 0, width: 60, height: 100),
                card: plain
            ).isEmpty,
            "a card narrower than its own controls was given a band"
        )
    }

    /// The wheel moves the rail by its own travel, one gesture at a time, and
    /// neither end goes past itself.
    func testTheRailTakesTheWheelDeltasAndStopsAtBothEnds() throws {
        let fixture = settledCardFixture(twelveStyles())
        defer { fixture.panel.orderOut(nil) }

        let rail = try XCTUnwrap(HUD.chipRowScrollView(in: fixture.host))
        let clip = rail.contentView
        let maximum = max(0, (rail.documentView?.frame.width ?? 0) - clip.bounds.width)
        XCTAssertGreaterThan(maximum, 200, "the fixture rail has no room to scroll")
        XCTAssertEqual(clip.bounds.origin.x, 0, accuracy: 0.5)

        // A trackpad's horizontal travel is applied as it comes: fingers left
        // reveal what is on the right, so the origin grows.
        XCTAssertTrue(HUD.scrollRail(scrollView: rail, step: -60))
        XCTAssertEqual(clip.bounds.origin.x, 60, accuracy: 0.5)

        XCTAssertTrue(HUD.scrollRail(scrollView: rail, step: -40))
        XCTAssertEqual(clip.bounds.origin.x, 100, accuracy: 0.5)

        // The other way comes back, and the left end is zero.
        XCTAssertTrue(HUD.scrollRail(scrollView: rail, step: 60))
        XCTAssertEqual(clip.bounds.origin.x, 40, accuracy: 0.5)
        for _ in 0 ..< 4 {
            _ = HUD.scrollRail(scrollView: rail, step: 400)
        }
        XCTAssertEqual(clip.bounds.origin.x, 0, accuracy: 0.5, "the rail scrolled past its start")

        // And the right end is the content that is left over.
        for _ in 0 ..< 8 {
            _ = HUD.scrollRail(scrollView: rail, step: -400)
        }
        XCTAssertEqual(
            clip.bounds.origin.x,
            maximum,
            accuracy: 0.5,
            "the rail did not come to rest at the end of its styles"
        )
    }

    /// A wheel with no horizontal axis spends its notch on the rail, and a
    /// vertical trackpad gesture is mapped onto the same sideways travel.
    func testTheRailTakesAWheelNotchAndAVerticalTrackpadGesture() throws {
        let fixture = settledCardFixture(twelveStyles())
        defer { fixture.panel.orderOut(nil) }

        let rail = try XCTUnwrap(HUD.chipRowScrollView(in: fixture.host))
        let clip = rail.contentView

        // Two fingers down the page: the gesture is vertical, and the row
        // takes the travel as its own because it has no vertical travel.
        let vertical = try XCTUnwrap(
            HUDWheelAxis.beginning(deltaX: 3, deltaY: -90),
            "a gesture with travel has no axis"
        )
        XCTAssertEqual(vertical, .vertical)
        XCTAssertTrue(
            HUD.scrollRail(
                scrollView: rail,
                step: vertical.step(deltaX: 3, deltaY: -90)
            )
        )
        XCTAssertEqual(clip.bounds.origin.x, 90, accuracy: 0.5)

        // One notch of a wheel: no horizontal axis at all, and the row takes it.
        let notch = try XCTUnwrap(HUDWheelAxis.beginning(deltaX: 0, deltaY: -3))
        XCTAssertEqual(notch, .vertical)
        XCTAssertTrue(HUD.scrollRail(scrollView: rail, step: notch.step(deltaX: 0, deltaY: -3)))
        XCTAssertEqual(clip.bounds.origin.x, 93, accuracy: 0.5)

        // A row that fits has no travel to apply.
        let fitting = cardFixture(Array(RewriteStyle.builtIns.prefix(2)))
        defer { fitting.panel.orderOut(nil) }
        fitting.host.layoutSubtreeIfNeeded()
        let fits = try XCTUnwrap(HUD.chipRowScrollView(in: fitting.host))
        XCTAssertLessThanOrEqual(
            fits.documentView?.frame.width ?? 0,
            fits.contentView.bounds.width + 0.5,
            "two styles do not fit the test card's rail"
        )
        XCTAssertFalse(
            HUD.scrollRail(scrollView: fits, step: -60),
            "a row that fits claimed the travel"
        )
        XCTAssertEqual(fits.contentView.bounds.origin.x, 0, accuracy: 0.5)
    }
}

private extension RewriteChipRow {
    /// Where the rail is clipped, from the row's leading edge: it starts where
    /// the original ends and stops where the next-version button begins.
    static func railViewport(rowWidth: CGFloat, showsRerun: Bool) -> (minX: CGFloat, maxX: CGFloat) {
        let leading = HUDRewriteLayout.versionArrowWidth
            + HUDRewriteLayout.chipGap
            + RewriteChipMetrics.chipWidth("Original")
        let trailing = HUDRewriteLayout.versionArrowWidth
            + (showsRerun ? HUDRewriteLayout.chipGap + HUDRewriteLayout.versionArrowWidth : 0)
        return (leading, max(leading, rowWidth - trailing))
    }
}
