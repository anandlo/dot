import AppKit
import CoreText
import DotCore
import SwiftUI

/// The rewrite layer of the transcript card.
///
/// It is one section under the body: a note when a version went somewhere
/// else, the two capsules when the check refused a draft, and the version row
/// the person reviews and navigates with. Nothing here takes the keyboard: the
/// panel can never become key, so a chip is a click and only a click.
extension HUDView {
    /// The body of a versioned card: the status of a running rewrite, then the
    /// selected version alone.
    ///
    /// The status is drawn from the phase, not from the tokens: it names the
    /// style the moment the request is made, so the card says what it is doing
    /// while the service has not answered yet, and it disappears when the
    /// rewrite is no longer arriving. Nothing about the block moves: its height
    /// is a layout token, and the card's own height is computed from the words
    /// that were there before the request, so the arrival of a token cannot
    /// resize the surface under the reader.
    ///
    /// The original is not repeated above the draft. The words the person
    /// asked about are the words they just said, and drawing them again, cut to
    /// two dull lines, put a second copy of the transcript over the answer
    /// while it arrived.
    @ViewBuilder
    func rewriteBody(_ card: RewriteCard) -> some View {
        let motion = RewriteVersionMotion.insertionOffset(
            direction: card.lastNavigation,
            reduceMotion: reduceMotion
        )
        let transition: AnyTransition = reduceMotion
            ? .opacity
            : .asymmetric(
                insertion: .offset(x: motion, y: 0).combined(with: .opacity),
                removal: .opacity
            )
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    if card.isStreaming {
                        ScrollView(.vertical) {
                            draftBody(card)
                                .font(HUDTheme.transcriptFont)
                                .lineSpacing(HUDTheme.transcriptLineSpacing)
                                .hudInk(.primary)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, HUDTheme.padding)
                                .padding(.vertical, HUDTheme.verticalPadding)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(DotScrollViewConfigurator(surface: "hud"))
                                // A body that has no words yet is drawn at nothing, so
                                // the first line of a rewrite does not sit on the
                                // surface as a stray mark before the stream fills it.
                                .opacity(card.visibleBodyText.isEmpty ? 0 : 1)
                                .animation(
                                    reduceMotion ? nil : .easeOut(duration: 0.16),
                                    value: card.visibleBodyText.isEmpty
                                )
                        }
                        .scrollIndicators(.never)
                        .defaultScrollAnchor(.top)
                        .accessibilityLabel(Text(card.selectedVersion.accessibilityLabel))
                        .accessibilityValue(Text(versionPosition(card)))
                    } else {
                        // A finished version is a reviewable take in its own
                        // right. It uses the Original's text view so selection,
                        // editing, undo and the first-click key path are the
                        // same words in the same surface; the edit lands on
                        // this version, never on the transcript it came from.
                        HUDInlineTranscriptView(
                            target: .version(
                                take: actions.rewriteTake?() ?? 0,
                                id: card.selectedVersionID
                            ),
                            text: card.selectedVersion.text,
                            isEditing: model.isEditingVersion,
                            usesSystemInk: usesSystemInk,
                            onBeginEditing: { actions.beginInlineEdit?($0) ?? false },
                            canEdit: { actions.canEditInline?($0) ?? false },
                            onEndEditing: { actions.endInlineEdit?($0) },
                            onUpdateText: { target, updated in
                                actions.updateTranscript?(target, updated)
                            },
                            stackPool: model.transcriptStacks,
                            destinationWidth: model.cardSize.width
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .frame(height: transcriptBodyHeight(card))
                        .accessibilityLabel(Text(card.selectedVersion.accessibilityLabel))
                        .accessibilityValue(Text(versionPosition(card)))
                    }
                }
                .id(card.selectedVersionID)
                .transition(transition)
            }
            .animation(
                reduceMotion ? nil : .easeOut(duration: RewriteVersionMotion.duration),
                value: card.selectedVersionID
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Transcript versions"))
    }

    /// The body's words, with the arrivals that are still coming up to the ink.
    ///
    /// The ramp is built from the chunk table the stream recorded, so it costs
    /// nothing once the last chunk is older than
    /// ``RewriteDraftRamp/duration``: the body is one `Text` again, and no frame
    /// carries a run that would only say "full ink". Before the first token the
    /// draft is empty and this is the selected version's words, unchanged and at
    /// full ink: the click does not take away the text the person was reading.
    ///
    /// - Parameter card: the layer the card is drawing.
    /// - Returns: the words, or the words in pieces while they arrive.
    @ViewBuilder
    func draftBody(_ card: RewriteCard) -> some View {
        let text = card.visibleBodyText
        // Counted once per published card, not on every frame of the ramp.
        let length = card.draftChunks.isEmpty ? 0 : text.count
        FrameRewriteDraftBody(
            source: frameSource,
            text: text,
            length: length,
            chunks: card.draftChunks,
            reduceMotion: reduceMotion,
            content: { text, runs in
                AnyView(runs.isEmpty ? Text(text) : HUDView.rampedText(
                    text,
                    runs: runs,
                    length: length,
                    usesSystemInk: usesSystemInk
                ))
            }
        )
    }

    /// One paragraph, with each arriving run drawn at its own strength.
    ///
    /// The pieces are concatenated `Text`, not an attributed string rebuilt per
    /// frame: the font, the line spacing and the colour are the ones the body
    /// already sets, and only the alpha of the newest words differs.
    ///
    /// - Parameters:
    /// The runs sit at the end of the draft, so their positions are found by
    /// walking back from the end, and the words before the first run (the
    /// settled part, which grows by one append per frame at most) are kept
    /// from the frame before while the draft and the boundary are the same.
    /// A frame's work is the arriving tail, not the paragraph.
    ///
    /// - Parameters:
    ///   - text: the whole draft.
    ///   - runs: the character ranges that are still arriving, in ascending order.
    ///   - length: how many characters `text` holds.
    ///   - usesSystemInk: whether the arriving words take the semantic primary ink.
    /// - Returns: the paragraph in pieces.
    static func rampedText(
        _ text: String,
        runs: [RewriteDraftRamp.Run],
        length: Int,
        usesSystemInk: Bool
    ) -> Text {
        var composed = Text("")
        var cursor = text.startIndex
        for run in runs {
            let lower = text.index(text.endIndex, offsetBy: run.range.lowerBound - length)
            let upper = text.index(text.endIndex, offsetBy: run.range.upperBound - length)
            guard lower >= cursor else { continue }
            if lower > cursor {
                composed = composed + (cursor == text.startIndex
                    ? settledPrefix(of: text, upTo: lower, boundary: run.range.lowerBound)
                    : Text(String(text[cursor ..< lower])))
            }
            composed = composed + Text(String(text[lower ..< upper]))
                .foregroundStyle(usesSystemInk
                    ? AnyShapeStyle(.primary.opacity(run.opacity))
                    : AnyShapeStyle(HUDTheme.ink.opacity(run.opacity)))
            cursor = upper
        }
        if cursor < text.endIndex {
            composed = composed + Text(String(text[cursor...]))
        }
        return composed
    }

    /// The draft's settled words as one piece, kept for the next frame.
    private static var settledPrefixMemo: (text: String, boundary: Int, piece: Text)?

    private static func settledPrefix(of text: String, upTo end: String.Index, boundary: Int) -> Text {
        if let memo = settledPrefixMemo, memo.boundary == boundary, memo.text == text {
            return memo.piece
        }
        let piece = Text(String(text[text.startIndex ..< end]))
        settledPrefixMemo = (text, boundary, piece)
        return piece
    }

    /// The position VoiceOver reads for the selected version.
    func versionPosition(_ card: RewriteCard) -> String {
        let index = card.selectedIndex + 1
        return "Version \(index) of \(card.versions.count)"
    }

    /// Everything under the body: one row, either the chips or the strip that
    /// says why a rewrite did not finish.
    ///
    /// The strip takes the chip row's place in the same 24 points, so a note
    /// never changes the card's height: nothing grows when it arrives and
    /// nothing shrinks when it goes, and the body keeps its lines.
    @ViewBuilder
    func rewriteSection(_ card: RewriteCard) -> some View {
        if card.showsChips || card.note != nil {
            let still = reduceMotion || DotMotion.reducesMotion
            ZStack(alignment: .leading) {
                if card.showsChips {
                    // The row stays mounted under a note and fades in place.
                    // Removing it let SwiftUI animate a picture of the row it
                    // had last drawn, and that picture kept the arc of the chip
                    // that was running: the arc is drawn from the card, so the
                    // row has to be rebuilt for the card that carries the note,
                    // which no longer runs anything. The fade is the row's own
                    // and starts one update later, so the note's arrival does
                    // not animate the row's ink or its arc.
                    RewriteChipRowFade(covered: card.note != nil, still: still) {
                        chipRow(card)
                    }
                }
                if let note = card.note {
                    noteStrip(card, note: note, still: still)
                        .transition(
                            still
                                ? .identity
                                : .asymmetric(
                                    insertion: .opacity
                                        .combined(with: .scale(scale: RewriteNoteMotion.entryScale))
                                        .animation(RewriteNoteMotion.entry),
                                    removal: .opacity
                                        .combined(with: .scale(scale: RewriteNoteMotion.entryScale))
                                        .animation(RewriteNoteMotion.exit)
                                )
                        )
                }
            }
            .frame(height: HUDRewriteLayout.chipHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, HUDTheme.padding)
            .padding(.top, HUDRewriteLayout.rowTopGap)
            .padding(.bottom, HUDState.verticalPadding)
            .animation(
                still ? nil : RewriteNoteMotion.entry,
                value: RewriteNoteRowKey(note: card.note, kind: card.noteKind)
            )
        }
    }

    /// The strip that stands in for the chips while a note is up.
    ///
    /// The sentence is fitted to the strip's line in the face it is drawn in,
    /// so the view never cuts it a second time. The retry is offered only when
    /// the runner says it could succeed, and it runs the style again rather
    /// than selecting the version the style already produced. The pointer's
    /// presence is passed on, because the strip is the only place the failure
    /// is explained and the countdown behind it holds while a person is reading
    /// it.
    ///
    /// - Parameters:
    ///   - card: the layer the card is drawing.
    ///   - note: the sentence the note carries.
    ///   - still: whether motion is reduced.
    /// - Returns: the strip, in the row's 24 points.
    @ViewBuilder
    func noteStrip(_ card: RewriteCard, note: String, still: Bool) -> some View {
        let retryStyle = card.noteRetryStyleID.flatMap { id in
            card.choices.first { $0.id == id }
        }
        RewriteNoteStrip(
            note: RewriteNoteFit.fitted(note, showsRetry: retryStyle != nil),
            kind: card.noteKind,
            onGlass: model.material == .glass,
            reduceMotion: still,
            retry: retryStyle.map { style in
                (title: style.title, perform: { actions.retryNote?(style.id) })
            },
            dismiss: { actions.dismissNote?() },
            hover: { inside in actions.noteHover?(inside) }
        )
    }

    /// The pinned original, the scrollable style chips and the arrows, in one
    /// row, left-aligned with the body text.
    func chipRow(_ card: RewriteCard) -> some View {
        FrameRewriteChipRow(
            source: frameSource,
            card: card,
            reduceMotion: reduceMotion,
            ending: model.rewriteEnding,
            actions: actions
        )
    }
}

/// The motion of the strip that takes the chip row's place.
///
/// The strip arrives over the 160 ms curve the card's tooltip uses, the chips
/// it replaces fade out faster, and the strip leaves over 180 ms while the
/// chips fade back in under it. Nothing here animates the card's size: the
/// strip and the chips are one row of the same height.
enum RewriteNoteMotion {
    /// The curve the strip arrives on.
    static let entry = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.16)
    /// The curve the strip leaves on, and the chips come back on.
    static let exit = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)
    /// How long the chips take to fade out under the arriving strip.
    static let chipsOut = Animation.easeOut(duration: 0.12)
    /// How far the strip is scaled as it arrives and as it leaves.
    static let entryScale: CGFloat = 0.98
}

/// What the note row's animation is keyed by.
///
/// The note's text and its kind, so the same sentence shown again animates
/// nothing while the countdown behind it restarts, and a second note changes
/// only the strip's content.
struct RewriteNoteRowKey: Equatable {
    var note: String?
    var kind: RewriteCard.NoteKind
}

/// The chip row under a note: kept mounted and faded under the strip.
///
/// A removed view is animated from a picture of itself, and a picture of the
/// running row keeps the arc the card no longer draws. The row therefore stays
/// in the tree and is rebuilt for the card that carries the note, so the arc
/// goes in the frame the phase changes.
///
/// The fade is the row's own state, written one update after the cover changes,
/// so the note's arrival does not animate the row's ink or its arc: the update
/// that covers the row draws it as the new card draws it. The content's
/// transaction carries no animation for the same reason.
private struct RewriteChipRowFade<Content: View>: View {
    /// Whether a note covers the row.
    let covered: Bool
    /// Whether motion is reduced, which cuts the row instead of fading it.
    let still: Bool
    @ViewBuilder let content: () -> Content

    @State private var opacity: Double

    /// - Parameters:
    ///   - covered: whether a note is already up when the row is first drawn.
    ///   - still: whether motion is reduced.
    ///   - content: the row itself.
    init(covered: Bool, still: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.covered = covered
        self.still = still
        self.content = content
        _opacity = State(initialValue: covered ? 0 : 1)
    }

    var body: some View {
        content()
            .transaction { $0.animation = nil }
            .opacity(opacity)
            .allowsHitTesting(!covered)
            .accessibilityHidden(covered)
            .animation(
                still ? nil : (covered ? RewriteNoteMotion.chipsOut : RewriteNoteMotion.exit),
                value: opacity
            )
            .onChange(of: covered) { _, isCovered in
                opacity = isCovered ? 0 : 1
            }
    }
}

/// Fits a note to the strip's own line.
///
/// The card's bound on a refusal is a safety bound, not a measurement: a
/// sentence of the full 240 characters is about 1,100 points of type at the
/// note's size, and the strip gives its text 469 points, or 445 beside the
/// retry. The sentence is therefore cut here, in the face the strip draws it
/// in, at the point where one ellipsis still fits the line, and the view is
/// handed a string it cannot need to cut again. A sentence that fits is
/// returned untouched, so the common refusals and notes read whole.
enum RewriteNoteFit {
    /// The mark that stands for the words that did not fit.
    static let ellipsis = "…"

    /// The sentence as the strip can draw it on one line.
    ///
    /// The head is taken from Core Text's own ellipsis truncation and then
    /// stepped back by whole characters until the text plus the single ellipsis
    /// measures within the strip's budget: the truncator's line can exceed the
    /// width it was given by a fraction of a point, and the head it keeps is
    /// not always the widest that fits. Characters rather than UTF-16 units are
    /// removed, so a grapheme cluster is never split, and an ellipsis the cut
    /// lands on is dropped before the mark is appended, so the result ends in
    /// exactly one.
    ///
    /// - Parameters:
    ///   - note: the sentence the card carries.
    ///   - showsRetry: whether the strip draws the retry control beside the text.
    /// - Returns: the sentence, or its longest prefix that fits followed by ``ellipsis``.
    static func fitted(_ note: String, showsRetry: Bool) -> String {
        let budget = HUDRewriteLayout.noteTextWidth(showsRetry: showsRetry)
        let font = DotType.nsFont(HUDRewriteLayout.noteFontSize, .regular)
        guard width(of: note, font: font) > budget else { return note }
        var head = truncatedHead(of: note, budget: budget, font: font)
        while true {
            while head.last == Character(ellipsis) {
                head.removeLast()
            }
            let candidate = head + ellipsis
            if width(of: candidate, font: font) <= budget {
                return candidate
            }
            guard !head.isEmpty else { return ellipsis }
            head.removeLast()
        }
    }

    /// The width a string takes on one line in the note's face.
    private static func width(of text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// The head Core Text keeps when it truncates the sentence to the budget.
    ///
    /// - Parameters:
    ///   - note: the sentence, longer than the budget.
    ///   - budget: the width the strip gives its text.
    ///   - font: the face the note is drawn in.
    /// - Returns: the longest whole-character prefix of `note` the truncator
    ///   kept, or the whole sentence when the truncator answers nothing usable,
    ///   which the caller then steps back from character by character.
    private static func truncatedHead(of note: String, budget: CGFloat, font: NSFont) -> String {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let line = CTLineCreateWithAttributedString(
            NSAttributedString(string: note, attributes: attributes)
        )
        let token = CTLineCreateWithAttributedString(
            NSAttributedString(string: ellipsis, attributes: attributes)
        )
        // The truncated line's runs carry ranges into the original sentence: the
        // last run is the ellipsis token, and where it starts is how many UTF-16
        // units of the sentence were kept.
        guard let truncated = CTLineCreateTruncatedLine(line, Double(budget), .end, token),
              let runs = CTLineGetGlyphRuns(truncated) as? [CTRun],
              let last = runs.last
        else { return note }
        let kept = max(0, CTRunGetStringRange(last).location)
        var head = ""
        var units = 0
        for character in note {
            let length = character.utf16.count
            guard units + length <= kept else { break }
            head.append(character)
            units += length
        }
        return head
    }
}

/// The strip that takes the chip row's place while a note is up.
///
/// One capsule the width of the row: the note's glyph, its sentence in the
/// card's primary ink, and at the trailing end a retry when one could succeed
/// and always a dismiss. The strip is the only place Dot says why a rewrite did
/// not finish, so it is also the thing that holds the note on screen while the
/// pointer rests on it.
struct RewriteNoteStrip: View {
    let note: String
    let kind: RewriteCard.NoteKind
    /// Whether the strip is drawn on the Glass material.
    let onGlass: Bool
    let reduceMotion: Bool
    /// The retry, when a click could succeed, with the title of the style it
    /// runs. `nil` for a refusal a retry cannot answer.
    var retry: (title: String, perform: () -> Void)?
    let dismiss: () -> Void
    let hover: (Bool) -> Void

    /// The capsule's tint.
    ///
    /// A failure is the warning colour at a wash, information is the card's own
    /// ink at a quieter one, so the two read apart at a glance without either
    /// competing with the words.
    private var tint: Color {
        kind == .failure
            ? HUDTheme.warning.opacity(0.14)
            : HUDTheme.ink.opacity(0.08)
    }

    /// The capsule's fill: the tint, over a black wash on Glass.
    ///
    /// The system material is lighter than the card's own surface, so a tint
    /// laid straight on it reads as neither the warning nor the card's ink.
    @ViewBuilder
    private var fill: some View {
        ZStack {
            if onGlass {
                Capsule(style: .circular)
                    .fill(Color.black.opacity(0.50))
            }
            Capsule(style: .circular)
                .fill(tint)
        }
    }

    /// The note's glyph, in the warning colour for a failure and the card's
    /// secondary ink for information.
    @ViewBuilder
    private var glyph: some View {
        if kind == .failure {
            Image(systemName: "exclamationmark.circle.fill")
                .font(DotType.font(12, .medium))
                .foregroundStyle(HUDTheme.warning)
        } else {
            Image(systemName: "info.circle")
                .font(DotType.font(12, .medium))
                .hudInk(.secondary)
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            glyph
                .frame(width: HUDRewriteLayout.noteGlyphWidth)
                .accessibilityHidden(true)

            // The id is the sentence, so a second note crosses over to its own
            // words inside the strip rather than swapping them in place.
            Text(note)
                .font(DotType.font(HUDRewriteLayout.noteFontSize, .regular))
                .hudInk(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, HUDRewriteLayout.noteGlyphGap)
                .padding(.trailing, HUDRewriteLayout.noteControlGap)
                .id(note)
                .transition(.opacity.animation(reduceMotion ? nil : RewriteNoteMotion.entry))

            if let retry {
                RewriteNoteButton(
                    symbol: "arrow.clockwise",
                    label: "Try again",
                    reduceMotion: reduceMotion,
                    perform: retry.perform
                )
                    .help("Run \(retry.title) again")
            }

            RewriteNoteButton(
                symbol: "xmark",
                label: "Dismiss",
                glyphSize: 9,
                reduceMotion: reduceMotion,
                perform: dismiss
            )
        }
        .padding(.leading, HUDRewriteLayout.chipHPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: HUDRewriteLayout.chipHeight)
        .background(fill)
        .contentShape(Capsule(style: .circular))
        .onHover { hover($0) }
    }
}

/// One control at the trailing end of the note strip.
///
/// It is the version arrows' 24 point target and their quiet ink, which rises
/// to the primary ink while the pointer is on it. A click is the only way in:
/// nothing here takes the keyboard's focus, so the HUD's key window during an
/// inline edit never draws a focus ring on a note.
struct RewriteNoteButton: View {
    let symbol: String
    let label: String
    /// The glyph's point size.
    var glyphSize: CGFloat = 9.5
    /// The weight the glyph is drawn at.
    var weight: DotType.Weight = .semibold
    let reduceMotion: Bool
    let perform: () -> Void

    @Environment(\.hudUsesSystemInk) private var usesSystemInk
    @State private var hovering = false

    /// The glyph's ink: quiet until the pointer is on the control, then the
    /// card's primary ink.
    private var ink: AnyShapeStyle {
        if hovering {
            return usesSystemInk ? AnyShapeStyle(.primary) : AnyShapeStyle(HUDTheme.ink)
        }
        return usesSystemInk ? AnyShapeStyle(.secondary) : AnyShapeStyle(HUDTheme.ink2)
    }

    var body: some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(DotType.font(glyphSize, weight))
                .foregroundStyle(ink)
                .frame(
                    width: HUDRewriteLayout.versionArrowWidth,
                    height: HUDRewriteLayout.chipHeight
                )
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
        }
        .buttonStyle(DotPressStyle())
        .onHover { hovering = $0 }
        .accessibilityLabel(Text(label))
    }
}

/// The arriving body of a rewrite, driven by the frame clock.
@MainActor
private struct FrameRewriteDraftBody: View {
    let source: HUDFrameSource
    let text: String
    /// How many characters `text` holds, or `0` when nothing is arriving.
    let length: Int
    let chunks: [RewriteDraftChunk]
    let reduceMotion: Bool
    let content: (String, [RewriteDraftRamp.Run]) -> AnyView

    var body: some View {
        let time = chunks.isEmpty ? 0 : source.rewriteTime
        let runs = RewriteDraftRamp.runs(
            chunks: chunks,
            length: length,
            time: time,
            reduceMotion: reduceMotion
        )
        content(text, runs)
    }
}

/// The style row, driven by the frame clock for its arc and fade.
@MainActor
private struct FrameRewriteChipRow: View {
    let source: HUDFrameSource
    let card: RewriteCard
    let reduceMotion: Bool
    let ending: RewriteEnding?
    let actions: HUDActions

    var body: some View {
        let time = (card.isStreaming || ending != nil) ? source.rewriteTime : 0
        RewriteChipRow(
            choices: card.choices,
            activeStyleID: card.activeStyleID,
            isStreaming: card.isStreaming,
            reduceMotion: reduceMotion,
            time: time,
            endedStyleID: ending?.styleID,
            endedAt: ending?.at,
            versions: card.versions,
            selectedVersionID: card.selectedVersionID,
            onOriginal: { actions.selectOriginal?() },
            onSelect: { style in
                if card.isStreaming && card.activeStyleID == style.id {
                    actions.cancelRewrite?()
                } else {
                    actions.rewrite?(style)
                }
            },
            onPrevious: { actions.previousVersion?() },
            onNext: { actions.nextVersion?() },
            revealStarted: { actions.revealStarted?() },
            onRerun: card.selectedVersion.styleID != nil && !card.isStreaming
                ? { actions.rerunRewrite?() }
                : nil
        )
    }
}

/// One style the card offers, or the pinned original.
///
/// The label is drawn in every state: the chip names the style whether it is
/// idle, has produced versions, or is the one arriving. Clicking the running chip
/// cancels the request, so the chip keeps that second meaning without losing its
/// name; the header's Stop button is the explicit action.
///
/// The chip that is arriving says so where the click happened: a conic arc
/// travels the capsule's own rim, and a soft glow follows its head inside the
/// capsule. Nothing is added around the chip, no fill changes, and the label is
/// the card's amber — so the work is legible in a still frame, in the place the
/// person is looking, without the solid fill that would compete with the white
/// selected pill. The pill stays on the version the card is showing until another
/// version arrives: a highlight that jumped to a style on the click would claim an
/// answer the service has not sent.
struct RewriteChip: View {
    let title: String
    /// The id of the style this chip offers, or `nil` for the pinned original.
    var styleID: String? = nil
    /// Whether this chip is the version the card is showing.
    let isSelected: Bool
    /// How many versions this style has produced. Zero means it has never run.
    var versionCount: Int = 0
    /// Whether this chip's style is the one arriving.
    let isRunning: Bool
    let reduceMotion: Bool
    /// The card's clock, in seconds.
    let time: Double
    /// When this chip's style stopped running, on the card's clock.
    var endedAt: Double? = nil
    let perform: () -> Void

    @State private var hovering = false

    /// The label's ink.
    ///
    /// A selected chip is dark type on the light fill. Every unselected chip is
    /// ``HUDTheme/ink2``, which holds a label above 4.5:1 on the card's dark
    /// surface in both the never-run and the versioned state; the version count
    /// separates those two for VoiceOver rather than the colour. The chip that is
    /// arriving is the card's amber at full strength: the arc carries the
    /// movement, so the label is the one steady thing that names the work, and a
    /// label that also pulsed would be two movements saying one thing.
    @Environment(\.hudUsesSystemInk) private var usesSystemInk

    private var titleStyle: AnyShapeStyle {
        if isSelected { return AnyShapeStyle(Color.black.opacity(0.86)) }
        if isRunning { return AnyShapeStyle(HUDTheme.recording) }
        return usesSystemInk ? AnyShapeStyle(.secondary) : AnyShapeStyle(HUDTheme.ink2)
    }

    /// Whether this chip is the one the service is answering.
    ///
    /// A chip that is both selected and running keeps the pill's dark ink but
    /// still draws the arc: a re-run of the style the person is already reading
    /// is the case where the work has to be loudest, because nothing else on the
    /// card changes.
    private var showsProcessing: Bool {
        isRunning
    }

    /// The head's angle, clockwise from the top of the capsule.
    ///
    /// Reduced motion parks the arc on the top-right quarter and the clock is
    /// not read at all: the arc is a still picture rather than a still frame of a
    /// moving one.
    private var headAngle: Double {
        reduceMotion
            ? HUDRewriteActivity.reducedMotionHeadDegrees
            : HUDRewriteActivity.arcHeadAngle(time: time, reduceMotion: false)
    }

    /// The trail behind the head, in degrees.
    private var trail: Double {
        HUDRewriteActivity.arcTrail(reduceMotion: reduceMotion)
    }

    /// How strongly the arc and the glow are drawn.
    ///
    /// One for the run, then the 140 ms the card gives the work to leave in.
    private var fade: Double {
        HUDRewriteActivity.arcFade(
            isRunning: isRunning,
            endedAt: endedAt,
            time: time,
            reduceMotion: reduceMotion
        )
    }

    /// The capsule's fill.
    ///
    /// The white of a selected chip, and the card's own control fill for every
    /// other state — the running one included, exactly like its neighbours. A
    /// running chip that tinted its fill amber mirrored the white pill's solid
    /// fill, so in stills only hue separated "working" from "selected"; the
    /// processing state is carried by the arc, the glow and the label alone.
    private var fill: Color {
        if isSelected { return HUDTheme.ink }
        return hovering ? HUDTheme.actionFillHover : HUDTheme.actionFill
    }

    var body: some View {
        Button(action: perform) {
            Text(title)
                .font(DotType.font(HUDRewriteLayout.chipFontSize, .medium))
                .foregroundStyle(titleStyle)
                .padding(.horizontal, HUDRewriteLayout.chipHPadding)
                .frame(height: HUDRewriteLayout.chipHeight)
                .background(Capsule(style: .circular).fill(fill))
                .overlay {
                    if showsProcessing || fade > 0 {
                        RewriteArcRing(
                            shape: Capsule(style: .circular),
                            head: headAngle,
                            trail: trail,
                            fade: fade,
                            glowOpacity: isSelected
                                ? HUDRewriteActivity.glowOpacityOnPill
                                : HUDRewriteActivity.glowOpacity,
                            tint: isSelected ? HUDTheme.arcOnPill : HUDTheme.recording
                        )
                    }
                }
                .contentShape(Capsule(style: .circular))
                .animation(hoverAnimation, value: hovering)
        }
        .buttonStyle(DotPressStyle())
        .onHover { hovering = $0 }
        .accessibilityLabel(Text(accessibilityLabel))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The hover fade, which follows the system's reduced-motion setting.
    private var hoverAnimation: Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.14)
    }

    private var accessibilityLabel: String {
        if isRunning {
            return "\(title), rewriting. Click to stop."
        }
        if isSelected {
            return "\(title), selected"
        }
        if versionCount == 1 {
            return "\(title), one version"
        }
        if versionCount > 1 {
            return "\(title), \(versionCount) versions"
        }
        return title
    }
}

/// The arc that says a rewrite is running, on a shape's own rim.
///
/// It is one shape stroked twice: a hairline track round the whole perimeter, and
/// the amber of the card falling from its head to nothing over
/// ``HUDRewriteActivity/arcTrail(reduceMotion:)`` degrees. The falloff is a conic
/// gradient rather than a trimmed path because a trimmed stroke ends in two cut
/// caps, and a cap on a capsule's rim is a tick that reads as a glitch.
///
/// The glow is a radial light centred on the point where the head meets the rim.
/// It is clipped to the shape, so nothing is drawn outside the capsule: a halo
/// outside a shape is the one kind of light this card does not draw. Both the
/// light and the arc fade together when the run ends.
///
/// The view draws no glyph and no fill of its own, so the same component is the
/// chip's moving arc and the header's 20 point ring.
struct RewriteArcRing<S: InsettableShape>: View {
    /// The shape whose rim the arc travels.
    let shape: S
    /// The head's angle, in degrees clockwise from the top.
    let head: Double
    /// How far the trail reaches behind the head, in degrees.
    let trail: Double
    /// How strongly the arc and the glow are drawn, from `0` to `1`.
    let fade: Double
    /// The opacity of the glow at its centre.
    var glowOpacity: Double = HUDRewriteActivity.glowOpacity
    /// Whether the glow is drawn.
    var showsGlow: Bool = true
    /// The colour of the arc and its glow.
    ///
    /// The card's amber is the running colour on its own surface. On the
    /// selected chip's cream pill the same amber is a light-on-light ring at
    /// about 1.5:1, so that chip draws the darker ``HUDTheme/arcOnPill``.
    var tint: Color = HUDTheme.recording

    /// The gradient's stops, from the model's own falloff.
    private var stops: [Gradient.Stop] {
        HUDRewriteActivity.arcStops(head: head, trail: trail).map { stop in
            Gradient.Stop(
                color: tint.opacity(stop.opacity),
                location: stop.location
            )
        }
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                shape
                    .inset(by: HUDRewriteActivity.trackLineWidth / 2)
                    .stroke(
                        Color.white.opacity(HUDRewriteActivity.trackOpacity),
                        lineWidth: HUDRewriteActivity.trackLineWidth
                    )

                shape
                    .inset(by: HUDRewriteActivity.arcLineWidth / 2)
                    .stroke(
                        AngularGradient(stops: stops, center: .center),
                        lineWidth: HUDRewriteActivity.arcLineWidth
                    )
                    .opacity(fade)

                if showsGlow, fade > 0 {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    tint.opacity(glowOpacity * fade),
                                    tint.opacity(0),
                                ],
                                center: .center,
                                startRadius: 0,
                                endRadius: HUDRewriteActivity.glowRadius
                            )
                        )
                        .frame(
                            width: HUDRewriteActivity.glowRadius * 2,
                            height: HUDRewriteActivity.glowRadius * 2
                        )
                        .position(
                            HUDRewriteActivity.capsuleRimPoint(
                                angleDegrees: head,
                                size: geometry.size
                            )
                        )
                }
            }
            .clipShape(shape)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A titled capsule used by the legacy Undo control. No current paste sets
/// `canUndo`, so the card does not draw one.
struct RewriteCapsuleButton: View {
    let title: String
    let perform: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hudUsesSystemInk) private var usesSystemInk
    @State private var hovering = false

    var body: some View {
        Button(action: perform) {
            Text(title)
                .font(DotType.font(HUDRewriteLayout.chipFontSize, .medium))
                .hudInk(.primary)
                .lineLimit(1)
                .padding(.horizontal, HUDRewriteLayout.actionHPadding)
                .frame(height: HUDRewriteLayout.actionHeight)
                .background(
                    Capsule(style: .circular)
                        .fill(hovering ? HUDTheme.actionFillHover : HUDTheme.actionFill)
                )
                .overlay {
                    Capsule(style: .circular)
                        .strokeBorder(HUDTheme.actionBorder, lineWidth: 0.75)
                }
                .contentShape(Capsule(style: .circular))
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
        }
        .buttonStyle(DotPressStyle())
        .onHover { hovering = $0 }
    }
}

/// A version arrow's request to bring the style it selected into view.
///
/// Only the arrows ask for this. A chip click and a completed version also
/// change `selectedVersionID`, and neither may move the rail: the wheel's
/// position belongs to the person reading the row, and a completion that
/// recentred it would take that position away mid-gesture.
struct RewriteChipReveal {
    private(set) var targetVersionID: Int?

    /// Asks the row to reveal the style of a version the arrow is selecting.
    mutating func request(versionID: Int?) {
        targetVersionID = versionID
    }

    /// Consumes the request once the selection has arrived.
    ///
    /// - Parameter selectedVersionID: the version the card now shows.
    /// - Returns: whether the selection is the one the arrow asked for.
    mutating func consume(selectedVersionID: Int) -> Bool {
        guard let target = targetVersionID else { return false }
        targetVersionID = nil
        return target == selectedVersionID
    }

    mutating func clear() {
        targetVersionID = nil
    }
}

/// The version row: a pinned Original, the scrollable style chips and the two
/// navigation arrows, all in the 24 points the card budgets.
///
/// Six built-in styles and the person's own can be wider than the card. The
/// style chips keep the row's height and scroll sideways instead of clipping
/// the last option, with the styles dissolving into the card over their last
/// points and a mark in its own slot past the clip to say so. The mark is a
/// sibling of the scroll view, not a layer over it: the styles end where its
/// slot begins, so it can never be drawn on a label, and it is an arrow rather
/// than the chevron of the next-version button, so the two never read as two of
/// the same control. The arrows and the original stay outside the scroll, so
/// the original is always one click away and the previous/next controls never
/// scroll off.
/// Every chip stays an accessible button; the row itself can take focus and
/// scroll with the arrow keys, and VoiceOver gets the same two actions by name.
/// Only keyboard navigation focuses the row. The island's panel becomes key
/// while its text is being edited, and a row that took focus from a click
/// would then draw the system focus ring around the styles.
struct RewriteChipRow: View {
    let choices: [RewriteStyle]
    let activeStyleID: String?
    let isStreaming: Bool
    let reduceMotion: Bool
    /// The card's clock, in seconds, shared by every chip's processing state.
    let time: Double
    /// The style whose run has just stopped, when one has.
    ///
    /// Only that chip draws the arc's fade-out: a completion moves the pill to a
    /// new version and a cancel moves it back to the original, and either way the
    /// work that is leaving belongs to the chip that was clicked.
    var endedStyleID: String?
    /// When that run stopped, on the card's clock.
    var endedAt: Double?
    let versions: [RewriteVersion]
    let selectedVersionID: Int
    let onOriginal: () -> Void
    let onSelect: (RewriteStyle) -> Void
    let onPrevious: () -> Void
    let onNext: () -> Void
    /// Tells the card that an arrow asked for the style the row is about to reveal.
    ///
    /// The row calls it once the arrow's selection has arrived and before it scrolls the rail
    /// to the style, so a reveal that lands while the card is still arriving is followed from
    /// its first write.
    let revealStarted: () -> Void
    let onRerun: (() -> Void)?
    /// Whether the row dissolves its trailing edge when the styles outgrow it.
    ///
    /// The fade is what keeps a cut label from ending on a hard edge. A test
    /// that proves the faded strip really held ink draws the same row twice,
    /// once with this off, so the control is the same chips at the same scroll
    /// position rather than a second copy of the layout. Nothing in the app
    /// turns it off.
    var drawsOverflowFade = true

    @State private var viewportWidth: CGFloat = 0
    @State private var focus = RewriteChipFocus()
    @State private var reveal = RewriteChipReveal()

    init(
        choices: [RewriteStyle],
        activeStyleID: String?,
        isStreaming: Bool,
        reduceMotion: Bool,
        time: Double = 0,
        endedStyleID: String? = nil,
        endedAt: Double? = nil,
        versions: [RewriteVersion] = [],
        selectedVersionID: Int = 0,
        drawsOverflowFade: Bool = true,
        onOriginal: @escaping () -> Void = {},
        onSelect: @escaping (RewriteStyle) -> Void,
        onPrevious: @escaping () -> Void = {},
        onNext: @escaping () -> Void = {},
        revealStarted: @escaping () -> Void = {},
        onRerun: (() -> Void)? = nil
    ) {
        self.choices = choices
        self.activeStyleID = activeStyleID
        self.isStreaming = isStreaming
        self.reduceMotion = reduceMotion
        self.time = time
        self.endedStyleID = endedStyleID
        self.endedAt = endedAt
        self.versions = versions
        self.selectedVersionID = selectedVersionID
        self.drawsOverflowFade = drawsOverflowFade
        self.onOriginal = onOriginal
        self.onSelect = onSelect
        self.onPrevious = onPrevious
        self.onNext = onNext
        self.revealStarted = revealStarted
        self.onRerun = onRerun
    }

    /// The width every style chip plus the trailing room needs, in points.
    static func contentWidth(for choices: [RewriteStyle]) -> CGFloat {
        RewriteChipMetrics.rowWidth(choices.map(\.title)) + HUDRewriteLayout.chipOverflowWidth
    }

    /// Whether the style chips have more than the card can show at once.
    ///
    /// - Parameters:
    ///   - contentWidth: what ``contentWidth(for:)`` measured.
    ///   - viewportWidth: the width the styles are clipped to. While the
    ///     chevron's slot is drawn this is the narrower viewport, and the
    ///     question only becomes more true of it, so the row cannot oscillate
    ///     between showing the chevron and hiding it.
    static func overflows(contentWidth: CGFloat, viewportWidth: CGFloat) -> Bool {
        guard viewportWidth > 0 else { return false }
        return contentWidth - HUDRewriteLayout.chipOverflowWidth > viewportWidth + 0.5
    }

    /// The width the pinned controls take from the row.
    static func pinnedWidth(showsRerun: Bool) -> CGFloat {
        let arrows = HUDRewriteLayout.versionArrowWidth * 2
        let original = RewriteChipMetrics.chipWidth("Original")
        let rerun = showsRerun ? HUDRewriteLayout.versionArrowWidth : 0
        let gaps = HUDRewriteLayout.chipGap * CGFloat(3 + (showsRerun ? 1 : 0))
        return arrows + original + rerun + gaps
    }

    /// Where the styles are clipped and where the overflow chevron is drawn.
    ///
    /// The row is an `HStack` of fixed parts and one flexible one, so these
    /// numbers are arithmetic the view cannot report and a test can. The styles
    /// are the only part that gives up width: the pinned controls keep theirs,
    /// and the chevron's slot comes out of the styles.
    ///
    /// - Parameters:
    ///   - rowWidth: the width the card gives the whole row.
    ///   - showsRerun: whether the rerun button is in the row.
    ///   - overflows: whether the styles have more than the row can show.
    /// - Returns: the viewport the styles are clipped to and the slot the
    ///   chevron is drawn in, the slot empty when every style fits.
    static func slots(rowWidth: CGFloat, showsRerun: Bool, overflows: Bool) -> RewriteChipRowSlots {
        let leading = HUDRewriteLayout.versionArrowWidth
            + HUDRewriteLayout.chipGap * 2
            + RewriteChipMetrics.chipWidth("Original")
        let trailing = HUDRewriteLayout.chipGap
            + HUDRewriteLayout.versionArrowWidth
            + (showsRerun ? HUDRewriteLayout.chipGap + HUDRewriteLayout.versionArrowWidth : 0)
        let slot = overflows
            ? HUDRewriteLayout.chipGap + HUDRewriteLayout.chipOverflowSlotWidth
            : 0
        return RewriteChipRowSlots(
            viewportOrigin: leading,
            viewportWidth: max(0, rowWidth - leading - trailing - slot),
            overflowWidth: overflows ? HUDRewriteLayout.chipOverflowSlotWidth : 0
        )
    }

    /// The width of the mark in the overflow slot, in points.
    ///
    /// It is a frame, not the symbol's ink: the mark is centred in it, so the
    /// clearance the row can promise is measured from this box.
    static let overflowMarkWidth: CGFloat = 10
    /// The least clearance the overflow mark keeps on each side, in points.
    static let minimumOverflowClearance: CGFloat = 8
    /// The space between the overflow mark and its neighbours, in points.
    ///
    /// The mark is centred in its slot, so the row's gap plus half of what the
    /// slot leaves around the mark is what separates the mark's frame from the
    /// clip before it and from the next-version button after it. The card asks
    /// for at least ``minimumOverflowClearance`` on both sides.
    static var overflowClearance: CGFloat {
        HUDRewriteLayout.chipGap + (HUDRewriteLayout.chipOverflowSlotWidth - overflowMarkWidth) / 2
    }

    private var selectedVersion: RewriteVersion? {
        versions.first { $0.id == selectedVersionID }
    }

    private var canGoPrevious: Bool {
        guard let index = versions.firstIndex(where: { $0.id == selectedVersionID }) else {
            return false
        }
        return index > 0
    }

    private var canGoNext: Bool {
        guard let index = versions.firstIndex(where: { $0.id == selectedVersionID }) else {
            return false
        }
        return index < versions.count - 1
    }

    private var previousVersionID: Int? {
        guard let index = versions.firstIndex(where: { $0.id == selectedVersionID }),
              index > 0
        else { return nil }
        return versions[index - 1].id
    }

    private var nextVersionID: Int? {
        guard let index = versions.firstIndex(where: { $0.id == selectedVersionID }),
              index < versions.count - 1
        else { return nil }
        return versions[index + 1].id
    }

    /// Asks for the previous version and remembers that the arrow, not a chip
    /// click or a completion, moved the selection.
    private func requestPrevious() {
        reveal.request(versionID: previousVersionID)
        onPrevious()
    }

    /// Asks for the next version and remembers the arrow's intent.
    private func requestNext() {
        reveal.request(versionID: nextVersionID)
        onNext()
    }

    private var overflows: Bool {
        Self.overflows(
            contentWidth: Self.contentWidth(for: choices),
            viewportWidth: viewportWidth
        )
    }

    var body: some View {
        HStack(spacing: HUDRewriteLayout.chipGap) {
            RewriteArrowButton(
                symbol: "chevron.left",
                label: "Previous version",
                isEnabled: canGoPrevious,
                reduceMotion: reduceMotion,
                perform: requestPrevious
            )

            RewriteChip(
                title: "Original",
                isSelected: selectedVersion?.isOriginal ?? true,
                versionCount: 1,
                isRunning: false,
                reduceMotion: reduceMotion,
                time: time
            ) {
                reveal.clear()
                onOriginal()
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: HUDRewriteLayout.chipGap) {
                        ForEach(choices) { style in
                            RewriteChip(
                                title: style.title,
                                styleID: style.id,
                                isSelected: selectedVersion?.styleID == style.id,
                                versionCount: versions.filter { $0.styleID == style.id }.count,
                                isRunning: isStreaming && activeStyleID == style.id,
                                reduceMotion: reduceMotion,
                                time: time,
                                endedAt: endedStyleID == style.id ? endedAt : nil
                            ) {
                                reveal.clear()
                                onSelect(style)
                            }
                            .id(style.id)
                        }
                    }
                    // Room for the last chip to scroll clear of the fade.
                    .padding(.trailing, HUDRewriteLayout.chipOverflowWidth)
                    .background(DotScrollViewConfigurator(surface: "hud"))
                }
                .scrollIndicators(.never)
                .background(
                    GeometryReader { geometry in
                        Color.clear.preference(
                            key: ChipViewportWidthKey.self,
                            value: geometry.size.width
                        )
                    }
                )
                .onPreferenceChange(ChipViewportWidthKey.self) { viewportWidth = $0 }
                .mask {
                    ChipViewportMask(fadesTrailingEdge: overflows && drawsOverflowFade)
                }
                .frame(height: HUDRewriteLayout.chipHeight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .focusable(interactions: .activate)
                .onMoveCommand { direction in scroll(direction, proxy: proxy) }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(Text("Transcript versions"))
                .accessibilityHint(Text("Scroll sideways to reach every style."))
                .accessibilityAction(named: Text("Scroll left")) {
                    scroll(.left, proxy: proxy)
                }
                .accessibilityAction(named: Text("Scroll right")) {
                    scroll(.right, proxy: proxy)
                }
                .accessibilityAction(named: Text("Previous version")) {
                    if canGoPrevious { requestPrevious() }
                }
                .accessibilityAction(named: Text("Next version")) {
                    if canGoNext { requestNext() }
                }
                .onAppear {
                    focus.update(ids: choices.map(\.id))
                    guard let styleID = selectedVersion?.styleID else { return }
                    // The selected version may be far down a long row. Opening
                    // the card on a scroll position that hides it would make the
                    // review start on the wrong version.
                    DispatchQueue.main.async {
                        proxy.scrollTo(styleID, anchor: .center)
                    }
                }
                .onChange(of: choices.map(\.id)) { _, ids in focus.update(ids: ids) }
                .onChange(of: selectedVersionID) { _, newValue in
                    // Only an arrow asks for a reveal. A chip click and a
                    // completed version also move the selection, and the rail
                    // must stay where the wheel put it for both.
                    guard reveal.consume(selectedVersionID: newValue),
                          let styleID = selectedVersion?.styleID
                    else { return }
                    // The card follows the rail from the reveal's first write: while the card is
                    // still arriving, the early steps are shorter than the residue window and
                    // would otherwise be read as the appearance's rounding and put back.
                    revealStarted()
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        proxy.scrollTo(styleID, anchor: .center)
                    }
                }
            }

            // The mark's own slot, after the clip. It is a sibling of the
            // scrolling styles rather than a layer over them, so the last chip
            // is cut at the clip and the mark is drawn on the card's surface.
            if overflows {
                ChipOverflowMark()
            }

            RewriteArrowButton(
                symbol: "chevron.right",
                label: "Next version",
                isEnabled: canGoNext,
                reduceMotion: reduceMotion,
                perform: requestNext
            )

            if let onRerun, let styleID = selectedVersion?.styleID,
               !isStreaming,
               let style = choices.first(where: { $0.id == styleID }) {
                RewriteRerunButton(
                    title: style.title,
                    reduceMotion: reduceMotion,
                    perform: onRerun
                )
            }
        }
        .frame(height: HUDRewriteLayout.chipHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Moves the row's focus by one chip and brings it into view.
    private func scroll(_ direction: MoveCommandDirection, proxy: ScrollViewProxy) {
        guard let target = focus.move(direction) else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            proxy.scrollTo(target, anchor: .center)
        }
    }
}

/// The horizontal slots the style viewport and the overflow chevron take.
///
/// It is a value so the row's geometry can be checked without a display: the
/// chips are clipped where ``viewportWidth`` ends, and the chevron is drawn
/// from ``overflowOrigin``, after the row's gap. The two never overlap.
struct RewriteChipRowSlots: Equatable {
    /// The x the style viewport starts at, from the row's leading edge.
    let viewportOrigin: CGFloat
    /// The width the styles are clipped to.
    let viewportWidth: CGFloat
    /// The width of the chevron's slot, or zero when every style fits.
    let overflowWidth: CGFloat

    /// The x the style viewport ends at, from the row's leading edge.
    var viewportMaxX: CGFloat { viewportOrigin + viewportWidth }

    /// The x the chevron's slot starts at, from the row's leading edge.
    var overflowOrigin: CGFloat {
        viewportMaxX + (overflowWidth > 0 ? HUDRewriteLayout.chipGap : 0)
    }

    /// The x the chevron's slot ends at, from the row's leading edge.
    var overflowMaxX: CGFloat { overflowOrigin + overflowWidth }
}

/// A small chevron that moves through the versions, disabled at the ends.
struct RewriteArrowButton: View {
    let symbol: String
    let label: String
    let isEnabled: Bool
    let reduceMotion: Bool
    let perform: () -> Void

    @Environment(\.hudUsesSystemInk) private var usesSystemInk
    @State private var hovering = false

    var body: some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(DotType.font(9.5, .semibold))
                .hudInk(isEnabled ? .secondary : .tertiary, opacity: isEnabled ? 1 : 0.55)
                .frame(
                    width: HUDRewriteLayout.versionArrowWidth,
                    height: HUDRewriteLayout.chipHeight
                )
                .background(
                    Capsule(style: .circular)
                        .fill(hovering && isEnabled ? HUDTheme.actionFillHover : HUDTheme.actionFill)
                )
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
        }
        .buttonStyle(DotPressStyle())
        .disabled(!isEnabled)
        .onHover { hovering = $0 }
        .accessibilityLabel(Text(label))
        .accessibilityHint(Text(isEnabled ? "" : "No version in that direction."))
    }
}

/// The one-click rerun of the selected style, appended as another version.
struct RewriteRerunButton: View {
    let title: String
    let reduceMotion: Bool
    let perform: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: perform) {
            Image(systemName: "arrow.clockwise")
                .font(DotType.font(9.5, .semibold))
                .hudInk(.secondary)
                .frame(
                    width: HUDRewriteLayout.versionArrowWidth,
                    height: HUDRewriteLayout.chipHeight
                )
                .background(
                    Capsule(style: .circular)
                        .fill(hovering ? HUDTheme.actionFillHover : HUDTheme.actionFill)
                )
                .contentShape(Rectangle())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovering)
        }
        .buttonStyle(DotPressStyle())
        .onHover { hovering = $0 }
        .accessibilityLabel(Text("Run \(title) again"))
        .accessibilityHint(Text("Adds another version without changing the one on screen."))
        .help("Run \(title) again")
    }
}

/// Where the arrow keys of a chip row point.
///
/// It is a value so the reach of the keyboard can be checked without a window:
/// the last chip is always reachable, and neither end moves past itself.
struct RewriteChipFocus: Equatable {
    private(set) var ids: [String] = []
    private(set) var index = 0

    /// The id the focus points at, when the row has one.
    var target: String? {
        ids.indices.contains(index) ? ids[index] : nil
    }

    /// Takes the row's ids, keeping the focus inside them.
    mutating func update(ids: [String]) {
        self.ids = ids
        index = min(index, max(ids.count - 1, 0))
    }

    /// Moves one chip, clamped at both ends.
    ///
    /// - Parameter direction: the arrow that was pressed.
    /// - Returns: the id to bring into view, or `nil` when there is nothing to
    ///   move to.
    @discardableResult
    mutating func move(_ direction: MoveCommandDirection) -> String? {
        switch direction {
        case .right:
            index = min(index + 1, max(ids.count - 1, 0))
        case .left:
            index = max(index - 1, 0)
        case .up, .down:
            return nil
        @unknown default:
            return nil
        }
        return target
    }
}

/// The width of a chip's label, measured with the font it is drawn in.
///
/// The row's overflow decision is made from the same measurement the layout
/// test uses, so "is there more than fits" is a number rather than a guess at
/// what SwiftUI did inside a scroll view.
///
/// The row asks for its widths on every body evaluation, so each title is
/// measured once and remembered. The memory is keyed by title and belongs to
/// the face it was measured in: a different font (the bundled face registered
/// after a fallback measured) empties it. It holds at most ``cacheLimit``
/// titles and starts over when it would hold more.
@MainActor
enum RewriteChipMetrics {
    static let cacheLimit = 256
    private static var widths: [String: CGFloat] = [:]
    private static var measuredFont: NSFont?
    #if DEBUG
    /// How many titles have been measured with the text system.
    static var debugMeasurements = 0
    #endif

    /// The width of one chip, padding included.
    static func chipWidth(_ title: String) -> CGFloat {
        let font = DotType.nsFont(HUDRewriteLayout.chipFontSize, .medium)
        if font !== measuredFont {
            widths.removeAll(keepingCapacity: true)
            measuredFont = font
        }
        if let width = widths[title] { return width }
        let width = measuredChipWidth(title, font: font)
        if widths.count >= cacheLimit {
            widths.removeAll(keepingCapacity: true)
        }
        widths[title] = width
        return width
    }

    /// The width of one chip measured now, with no memory.
    static func measuredChipWidth(
        _ title: String,
        font: NSFont = DotType.nsFont(HUDRewriteLayout.chipFontSize, .medium)
    ) -> CGFloat {
        #if DEBUG
        debugMeasurements += 1
        #endif
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        return ceil((title as NSString).size(withAttributes: attributes).width)
            + HUDRewriteLayout.chipHPadding * 2
    }

    /// How many titles are remembered.
    static var cachedTitleCount: Int { widths.count }

    /// The width of a row of titles, gaps included.
    static func rowWidth(_ titles: [String]) -> CGFloat {
        let widths = titles.map(chipWidth)
        return widths.reduce(0, +)
            + CGFloat(max(0, widths.count - 1)) * HUDRewriteLayout.chipGap
    }
}

/// The mask that dissolves the styles into the card before the clip.
///
/// It is opaque for the whole viewport and falls to clear over the last
/// ``HUDRewriteLayout/chipOverflowWidth`` points. A label or a capsule the clip
/// cuts has already faded out by then, so the row ends on the card's surface
/// rather than on the hard edge of a half-drawn glyph. A fade painted *over*
/// the chips could only lay the card's colour on top of them; a mask takes the
/// content away and leaves the surface the row really sits on.
///
/// The mask only fades while the styles have more than the row can show. A row
/// that fits is drawn exactly as it was.
private struct ChipViewportMask: View {
    let fadesTrailingEdge: Bool

    /// The opacity ramp, as fractions of the fade's width.
    ///
    /// A straight line leaves a quarter of the ink on the last few points,
    /// which reads as a broken glyph rather than as a row that continues. This
    /// ramp is gone by the halfway point: at 26 points wide, the last 13 points
    /// of the viewport are fully clear, so a label the clip cuts leaves nothing
    /// beside the overflow mark, no fragment of a letter and no cut edge of a
    /// capsule. The first quarter still carries a soft edge, so no seam shows
    /// inside the chips that are whole.
    static let fadeStops: [Gradient.Stop] = [
        .init(color: .black, location: 0),
        .init(color: .black.opacity(0.25), location: 0.25),
        .init(color: .clear, location: 0.5),
        .init(color: .clear, location: 1),
    ]

    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(.black)
            if fadesTrailingEdge {
                LinearGradient(
                    stops: Self.fadeStops,
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: HUDRewriteLayout.chipOverflowWidth)
            }
        }
    }
}

/// The mark that says the chip row continues, in its own slot.
///
/// The slot is a sibling of the scrolling styles, past the clip, so the mark is
/// drawn on the card's surface. It is an arrow, not the chevron of the
/// next-version button beside it: the row's other rightward mark is a control
/// with a capsule, and two chevrons a few points apart read as two of the same
/// thing. Its frame is the width ``RewriteChipRow/overflowMarkWidth`` promises,
/// centred in the slot, so it keeps ``RewriteChipRow/overflowClearance`` points
/// from the clip and from the button.
private struct ChipOverflowMark: View {
    var body: some View {
        Image(systemName: "arrow.right")
            .font(DotType.font(8.5, .semibold))
            .hudInk(.tertiary)
            .frame(
                width: RewriteChipRow.overflowMarkWidth,
                height: RewriteChipRow.overflowMarkWidth
            )
            .frame(
                width: HUDRewriteLayout.chipOverflowSlotWidth,
                height: HUDRewriteLayout.chipHeight
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct ChipViewportWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
