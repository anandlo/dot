import AppKit
import DotCore
import SwiftUI
import XCTest

@testable import Dot

/// The finished rewrite is reviewed in the same native text view as the
/// Original, so a person can select and edit the words they are looking at.
/// A draft is still read-only until it is a finished version.
@MainActor
final class HUDRewriteEditTests: XCTestCase {
    override func setUp() {
        super.setUp()
        FontFixture.register()
    }

    private func textViews(in view: NSView) -> [NSTextView] {
        var found: [NSTextView] = []
        if let text = view as? NSTextView { found.append(text) }
        for subview in view.subviews {
            found.append(contentsOf: textViews(in: subview))
        }
        return found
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

    private func host(_ model: HUDModel, actions: HUDActions) -> (OffscreenWindow, HUDHostingView) {
        let size = model.cardSize
        let window = OffscreenWindow(size: size)
        window.backgroundColor = .clear
        window.isOpaque = false
        window.ignoresMouseEvents = true
        let root = AnyView(
            HUDView(
                model: model,
                showsShadow: false,
                animated: false,
                actions: actions
            )
            .frame(width: size.width, height: size.height)
        )
        let host = HUDHostingView(rootView: root)
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    func testAFinishedVersionIsSelectableAndEditableLikeTheOriginal() throws {
        let words = "Send Priya the report by 5 pm; don't forget the appendix."
        let card = finishedCard(words)
        let model = HUDModel()
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.cardSize = HUD.transcriptSize(text: card.original, rewrite: card)
        model.mode = .transcript(text: card.original, delivery: .pasted, elapsed: "0:05")
        model.rewrite = card

        var actions = HUDActions()
        actions.beginInlineEdit = { target in model.inlineEditTarget = target; return true }
        actions.canEditInline = { _ in true }
        actions.endInlineEdit = { _ in model.inlineEditTarget = nil }
        actions.updateTranscript = { _, updated in
            guard var current = model.rewrite else { return }
            let selected = current.selectedVersionID
            let versions = current.versions.map { version -> RewriteVersion in
                guard version.id == selected else { return version }
                return RewriteVersion(
                    id: version.id,
                    origin: version.origin,
                    title: version.title,
                    text: updated,
                    ordinal: version.ordinal
                )
            }
            current = RewriteCard(
                original: current.original,
                choices: current.choices,
                takenAt: current.takenAt,
                phase: current.phase,
                versions: versions,
                selectedVersionID: selected,
                draft: current.draft,
                draftChunks: current.draftChunks,
                note: current.note,
                noteKind: current.noteKind,
                noteRetryStyleID: current.noteRetryStyleID,
                destination: current.destination,
                deliveryDestination: current.deliveryDestination,
                canUndo: current.canUndo,
                lastNavigation: current.lastNavigation
            )
            model.rewrite = current
        }
        actions.copyVersion = { _, _, _ in }
        actions.pasteVersion = { _, _, _ in }
        actions.selectOriginal = {}
        actions.previousVersion = {}
        actions.nextVersion = {}
        actions.rerunRewrite = {}
        actions.settings = {}
        actions.close = {}

        let (window, host) = host(model, actions: actions)
        defer { window.orderOut(nil) }

        let views = textViews(in: host)
        let textView = try XCTUnwrap(
            views.first,
            "a finished rewrite body has no NSTextView; only the Original can be selected"
        )
        XCTAssertEqual(textView.string, words)
        XCTAssertTrue(textView.isSelectable, "the rewritten words cannot be selected")
        XCTAssertTrue(textView.isEditable, "the rewritten words cannot be edited")

        textView.selectedRange = NSRange(location: 0, length: 4)
        XCTAssertEqual(textView.selectedRange, NSRange(location: 0, length: 4))

        textView.insertText("Typed", replacementRange: NSRange(location: 0, length: 4))
        XCTAssertEqual(
            model.rewrite?.selectedVersion.text,
            "Typed Priya the report by 5 pm; don't forget the appendix.",
            "typing in the rewrite body did not reach the selected version"
        )
    }

    func testAStreamingDraftHasNoEditableTextView() throws {
        var card = finishedCard("Send Priya the report by 5 pm; don't forget the appendix.")
        card.phase = .rewriting(styleID: "concise", title: "Concise")
        card.draft = "Send Priya"
        let model = HUDModel()
        model.isVisible = true
        model.presence = 1
        model.content = 1
        model.cardSize = HUD.transcriptSize(text: card.original, rewrite: card)
        model.mode = .transcript(text: card.original, delivery: .pasted, elapsed: "0:05")
        model.rewrite = card

        var actions = HUDActions()
        actions.copyVersion = { _, _, _ in }
        actions.pasteVersion = { _, _, _ in }
        actions.selectOriginal = {}
        actions.previousVersion = {}
        actions.nextVersion = {}
        actions.rerunRewrite = {}
        actions.settings = {}
        actions.close = {}

        let (window, host) = host(model, actions: actions)
        defer { window.orderOut(nil) }

        let editable = textViews(in: host).filter(\.isEditable)
        XCTAssertTrue(
            editable.isEmpty,
            "a draft is not a finished version and must not be editable"
        )
    }
}
