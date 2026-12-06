import AppKit
import DotCore
import SwiftUI
import XCTest

@testable import Dot

/// Pixels for the two states of a rewritten body: a finished version a person
/// is selecting words in, and the same version while it is still streaming.
/// The host is parked off every display and is never made key.
@MainActor
final class HUDRewriteEditRenderTests: XCTestCase {
    override func setUp() {
        super.setUp()
        FontFixture.register()
    }

    private static func directory() throws -> URL {
        guard let value = DotMigration.environment("HUD_FRAMES_DIR"), !value.isEmpty else {
            throw XCTSkip("Set DOT_HUD_FRAMES_DIR to render the rewrite edit states.")
        }
        let url = URL(fileURLWithPath: value, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func textViews(in view: NSView) -> [NSTextView] {
        var found: [NSTextView] = []
        if let text = view as? NSTextView { found.append(text) }
        for subview in view.subviews {
            found.append(contentsOf: textViews(in: subview))
        }
        return found
    }

    private func render(_ card: RewriteCard, selection: NSRange?, name: String) throws {
        let model = HUDModel()
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.material = .black
        model.cardSize = HUD.transcriptSize(text: card.original, rewrite: card)
        model.mode = .transcript(text: card.original, delivery: .pasted, elapsed: "0:05")
        model.rewrite = card

        let size = model.cardSize
        let window = OffscreenWindow(size: size)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.ignoresMouseEvents = true
        defer { window.orderOut(nil) }

        let root = AnyView(
            HUDView(
                model: model,
                showsShadow: false,
                animated: false,
                actions: previewActions(),
                reduceMotionOverride: true
            )
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark)
        )
        let host = HUDHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        host.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()

        if let selection {
            let textView = try XCTUnwrap(textViews(in: host).first, "no native body to select in")
            textView.selectedRange = selection
            host.layoutSubtreeIfNeeded()
        }

        let bitmap = NSBitmapImageRep(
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
        )
        let image = try XCTUnwrap(bitmap)
        image.size = size
        host.cacheDisplay(in: NSRect(origin: .zero, size: size), to: image)
        let data = try XCTUnwrap(image.representation(using: .png, properties: [:]))
        try data.write(
            to: Self.directory().appendingPathComponent("\(name).png"),
            options: .atomic
        )
        XCTAssertGreaterThan(data.count, 10_240, "\(name).png is too small")
        XCTAssertEqual(image.pixelsWide, Int(size.width) * 2)
        XCTAssertEqual(image.pixelsHigh, Int(size.height) * 2)
    }

    private func previewActions() -> HUDActions {
        var actions = HUDActions()
        actions.copyVersion = { _, _, _ in }
        actions.pasteVersion = { _, _, _ in }
        actions.selectOriginal = {}
        actions.previousVersion = {}
        actions.nextVersion = {}
        actions.rerunRewrite = {}
        actions.beginInlineEdit = { _ in true }
        actions.canEditInline = { _ in true }
        actions.endInlineEdit = { _ in }
        actions.updateTranscript = { _, _ in }
        actions.settings = {}
        actions.close = {}
        return actions
    }

    private func finishedCard(_ text: String) -> RewriteCard {
        var card = RewriteCard(
            original: "Send the report to Priya by 5 pm, and don't forget the appendix.",
            choices: RewriteStyle.builtIns,
            destination: "Mail"
        )
        card.append(id: 1, style: .concise, text: text)
        return card
    }

    func testFinishedVersionRendersWithASelection() throws {
        let words = "Send Priya the report by 5 pm; don't forget the appendix."
        let card = finishedCard(words)
        try render(card, selection: NSRange(location: 0, length: 14), name: "rewrite-edit-finished-selection")
    }

    func testStreamingVersionRendersWithoutASelection() throws {
        var card = finishedCard("Send Priya")
        card.phase = .rewriting(styleID: "concise", title: "Concise")
        card.draft = "Send Priya"
        try render(card, selection: nil, name: "rewrite-edit-streaming")
    }
}
