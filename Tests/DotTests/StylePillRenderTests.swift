import AppKit
import SwiftUI
import XCTest
@testable import Dot

/// The Styles row in Settings has to say which style is selected, and whether
/// each style is on, at a glance and in both appearances.
///
/// Every pill is drawn on the card surface it sits on in Settings, and the
/// colours are read back from the pixels, so a token that looks right in code
/// but composites to something else on the card still fails.
@MainActor
final class StylePillRenderTests: XCTestCase {
    private static let inset: CGFloat = 8
    private static let pillHeight: CGFloat = 26

    private struct Surface: View {
        let content: AnyView
        var body: some View {
            ZStack(alignment: .topLeading) {
                DotTheme.paper
                DotTheme.cardFill
                content
                    .fixedSize()
                    .padding(StylePillRenderTests.inset)
            }
        }
    }

    private struct RGB {
        let r: Double, g: Double, b: Double

        var luminance: Double {
            func linear(_ c: Double) -> Double {
                c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }

        func contrast(with other: RGB) -> Double {
            let high = max(luminance, other.luminance)
            let low = min(luminance, other.luminance)
            return (high + 0.05) / (low + 0.05)
        }
    }

    private static func render(_ view: some View, dark: Bool) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: Surface(content: AnyView(view)))
        host.frame = NSRect(x: 0, y: 0, width: 220, height: 42)
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.layoutSubtreeIfNeeded()
        let bounds = host.bounds
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(bounds.width) * 2,
            pixelsHigh: Int(bounds.height) * 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = bounds.size
        host.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    /// The colour at a point, in points from the top left.
    private static func color(_ rep: NSBitmapImageRep, x: CGFloat, y: CGFloat) throws -> RGB {
        let color = try XCTUnwrap(rep.colorAt(x: Int(x * 2), y: Int(y * 2)))
        return RGB(r: Double(color.redComponent), g: Double(color.greenComponent), b: Double(color.blueComponent))
    }

    /// The pill's own fill, read inside the leading cap, clear of the dot.
    private static func fill(_ rep: NSBitmapImageRep) throws -> RGB {
        try color(rep, x: inset + 4, y: inset + pillHeight / 2)
    }

    /// The strongest contrast any pixel of the dot makes with the pill: the
    /// centre of a filled dot, or the stroke of a hollow ring.
    private static func dotContrast(_ rep: NSBitmapImageRep, against fill: RGB) throws -> Double {
        var best = 1.0
        let originX = inset + 10
        let originY = inset + pillHeight / 2 - 3
        for dy in 0..<12 {
            for dx in 0..<12 {
                let point = try color(rep, x: originX + CGFloat(dx) / 2, y: originY + CGFloat(dy) / 2)
                best = max(best, point.contrast(with: fill))
            }
        }
        return best
    }

    /// The strongest contrast with the pill in the 6 pt gap between the dot
    /// and the title. It is plain fill only while the dot holds its slot: drop
    /// the dot and the title slides into it.
    private static func gapContrast(_ rep: NSBitmapImageRep, against fill: RGB) throws -> Double {
        var best = 1.0
        for x in stride(from: inset + 17, through: inset + 21, by: 0.5) {
            for y in stride(from: inset + 8, through: inset + 18, by: 0.5) {
                best = max(best, try color(rep, x: x, y: y).contrast(with: fill))
            }
        }
        return best
    }

    private static func pill(on: Bool, selected: Bool) -> some View {
        StylePillButton(title: "Concise", dot: on, isSelected: selected) {}
    }

    func testTheSelectedPillStandsApartFromItsNeighboursInBothAppearances() throws {
        for dark in [false, true] {
            let selected = try Self.fill(Self.render(Self.pill(on: true, selected: true), dark: dark))
            let idle = try Self.fill(Self.render(Self.pill(on: true, selected: false), dark: dark))
            XCTAssertGreaterThanOrEqual(
                selected.contrast(with: idle),
                3,
                "selected and idle fills are too close in \(dark ? "dark" : "light") mode"
            )
        }
    }

    func testEveryStateDotHoldsThreeToOneOnItsPill() throws {
        for dark in [false, true] {
            for selected in [false, true] {
                for on in [false, true] {
                    let rep = try Self.render(Self.pill(on: on, selected: selected), dark: dark)
                    let fill = try Self.fill(rep)
                    XCTAssertLessThan(
                        try Self.gapContrast(rep, against: fill),
                        1.3,
                        "the title has moved into the dot's slot"
                    )
                    let contrast = try Self.dotContrast(rep, against: fill)
                    XCTAssertGreaterThanOrEqual(
                        contrast,
                        3,
                        "\(on ? "on" : "off") dot on a \(selected ? "selected" : "idle") pill in \(dark ? "dark" : "light") mode"
                    )
                }
            }
        }
    }

    func testTheSelectedLabelReadsOnTheSelectedFill() throws {
        for dark in [false, true] {
            let rep = try Self.render(Self.pill(on: true, selected: true), dark: dark)
            let fill = try Self.fill(rep)
            // The pill must run past the scanned box, or the scan would read
            // the card beside a pill that has lost its title.
            XCTAssertLessThan(
                try Self.color(rep, x: Self.inset + 64, y: Self.inset + 23).contrast(with: fill),
                1.1,
                "the pill ends before its title would"
            )
            var best = 1.0
            for x in stride(from: Self.inset + 22, to: Self.inset + 60, by: 0.5) {
                for y in stride(from: Self.inset + 7, to: Self.inset + 19, by: 0.5) {
                    best = max(best, try Self.color(rep, x: x, y: y).contrast(with: fill))
                }
            }
            XCTAssertGreaterThanOrEqual(best, 4.5, "label in \(dark ? "dark" : "light") mode")
        }
    }

    /// Writes every state of the row as one sheet per appearance, for review
    /// by eye. Runs only when a directory is given.
    func testWriteTheStylesRowSheet() throws {
        guard let path = ProcessInfo.processInfo.environment["DOT_RENDER_UI_DIR"] else {
            throw XCTSkip("Set DOT_RENDER_UI_DIR to write the Styles row sheet.")
        }
        let row = HStack(spacing: 6) {
            StylePillButton(title: "Agent prompt", dot: true, isSelected: true) {}
            StylePillButton(title: "Concise", dot: true, isSelected: false) {}
            StylePillButton(title: "Casual", dot: false, isSelected: false) {}
            StylePillButton(title: "Gen Z", dot: false, isSelected: true) {}
            StylePillButton(title: "+ Add style", dot: nil, isSelected: false) {}
        }
        for dark in [false, true] {
            let host = NSHostingView(rootView: ZStack {
                DotTheme.paper
                DotTheme.cardFill
                row.padding(14)
            }.fixedSize())
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.frame = NSRect(origin: .zero, size: host.fittingSize)
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: path)
                .appendingPathComponent("style-pills-\(dark ? "dark" : "light").png"))
        }
    }
}
