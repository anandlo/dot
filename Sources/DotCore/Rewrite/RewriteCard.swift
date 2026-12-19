import Foundation

/// One card's contribution to the archive: the words, the instant they were
/// delivered, and the completed rewrites made from them.
public struct RewriteArchiveRecord: Equatable, Sendable {
    /// The transcript the versions are of.
    public let text: String
    /// When that transcript was delivered.
    public let takenAt: Date
    /// The completed rewrites, in the order they were asked for.
    public let versions: [RewriteVersion]

    public init(text: String, takenAt: Date, versions: [RewriteVersion]) {
        self.text = text
        self.takenAt = takenAt
        self.versions = versions
    }
}

/// The rewrite layer of the transcript card.
///
/// It is a value, and the HUD draws it: the card has one shape and one set of
/// measurements whether it shows a bare transcript or the chips, and a separate
/// window for a rewrite would be a second surface to find.
///
/// The layer holds every version the take has produced, with the original at
/// index 0. Selecting a version changes only what the card shows and what Copy
/// and Paste would deliver; it never writes anywhere on its own. Each version is
/// built from ``original``, never from the version before it.
public struct RewriteCard: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Chips idle under the words.
        case offered
        /// A style is running; the draft streams into the body.
        case rewriting(styleID: String, title: String)
        /// An explicit Paste wrote the named version where the transcript was.
        case applied(versionID: Int)
        /// An explicit Copy put the named version on the clipboard.
        case copied(versionID: Int)
        /// The attempt did not finish.
        case failed
    }

    /// Which way the selection moved, for the brief directional transition.
    public enum Navigation: Equatable, Sendable {
        case previous
        case next
    }

    /// How a note under the body is drawn.
    ///
    /// A failure is a mark of warning and the warning tint, and a person who is
    /// not looking at the card may still need to hear it. Information is the
    /// card saying what it did, in the card's own quiet ink.
    public enum NoteKind: Equatable, Sendable {
        /// Something went wrong.
        case failure
        /// The card is explaining an act it carried out.
        case information
    }

    /// The sentence the card shows when a Paste had to fall back to the clipboard.
    public static let clipboardNote = "Couldn't replace the text in this app. The version is on the clipboard."
    /// The sentence the card shows when an explicit paste at the cursor could
    /// not be sent and the version went to the clipboard instead.
    public static let pasteFailedNote = "Couldn't paste at the cursor. The version is on the clipboard."
    /// The sentence the card shows when the attempt did not finish.
    public static let failureNote = "The rewrite didn't finish."
    /// The sentence the card shows when the service cut the answer off.
    public static let truncationNote = "The rewrite was cut off, so nothing was added."
    /// The sentence the card shows when an inline edit cleared older versions.
    public static let rebaseNote = "The transcript changed, so the earlier versions were cleared."
    /// The sentence the card shows when the original is not the text that was
    /// inserted, so replacing it would not be a truthful restore.
    public static let originalDiffersNote =
        "The original is not the text that was inserted. It is on the clipboard."

    /// The longest reason note the card states, in characters.
    ///
    /// It is a safety bound and not the measurement of a line: the sanitizer
    /// already caps a service's message at this length, and the strip fits the
    /// sentence to the width it has in the face it draws, so the card states the
    /// whole sentence a message can hold and the view cuts it where it stops
    /// fitting.
    static let refusalNoteMaximumCharacters = ProviderErrorText.maximumCharacters

    /// The sentence the card shows for an attempt that threw.
    ///
    /// A refusal is the one failure the person can act on: a spent allowance
    /// resets, a key the service rejects is replaced in Settings. The note
    /// therefore keeps the head of what the service said, cut after its first
    /// sentence, so the card names the reason instead of reporting that
    /// something went wrong. A refused status also says the rewrite was refused
    /// rather than that it failed, because the sentence is short enough for the
    /// one line and the distinction is what the person acts on. An unreachable
    /// service has no reason to quote but is still worth telling apart from a
    /// failed attempt.
    ///
    /// Every other error is ``failureNote``, unchanged: the card has nothing
    /// more to say about it than that the rewrite did not finish.
    ///
    /// - Parameter error: what the attempt threw.
    /// - Returns: the note for the card, never empty.
    public static func refusalNote(for error: Error) -> String {
        guard let error = error as? ProviderError else { return failureNote }
        switch error {
        case .rejected(let status, let message):
            guard let detail = ProviderErrorText.sanitized(message) else {
                return "Rewrite refused (HTTP \(status))."
            }
            return cappedRefusalNote("Rewrite refused: " + firstSentence(of: detail))
        case .transport:
            return "Couldn't reach the service for the rewrite."
        case .unavailable, .missingCredential, .invalidResponse, .noSpeech, .unsupported:
            return failureNote
        }
    }

    /// The head of a service message, up to and including its first full stop.
    ///
    /// A service puts the reason in its first sentence and the way to the
    /// console, or a repeat of the request, after it. The card has one line, so
    /// only the sentence that names the reason is kept.
    ///
    /// - Parameter message: the message, already sanitized.
    /// - Returns: the message up to the first `. ` with the full stop kept, or
    ///   the whole message when it holds no sentence break.
    private static func firstSentence(of message: String) -> String {
        guard let end = message.range(of: ". ") else { return message }
        return String(message[..<end.lowerBound]) + "."
    }

    /// A refusal note cut to the length the one-line layout holds.
    ///
    /// - Parameter note: the note, before the cap.
    /// - Returns: the note, ending in `…` when it was cut.
    private static func cappedRefusalNote(_ note: String) -> String {
        guard note.count > refusalNoteMaximumCharacters else { return note }
        return String(note.prefix(refusalNoteMaximumCharacters - 1)) + "…"
    }

    /// The words the take was made of. Every generation uses these, and every
    /// version is a function of them.
    public var original: String
    /// When those words were delivered, or `nil` when this card was not built
    /// from a delivery.
    ///
    /// It is the day the archive files the card's rewrites under. It travels
    /// with the card rather than being looked up afterwards because the history
    /// keeps the first date it saw for a sentence: a take delivered again on
    /// another day would otherwise have its rewrite filed under the earlier
    /// one. A card built for a preview, or one whose words came from the
    /// history, has no delivery of its own.
    public var takenAt: Date?
    /// The styles the card offers, built-ins first.
    public var choices: [RewriteStyle]
    /// Where the layer is.
    public var phase: Phase
    /// The original followed by every successful generation, in request order.
    public var versions: [RewriteVersion]
    /// The id of the version the body and Copy/Paste act on.
    public var selectedVersionID: Int
    /// The rewrite as it arrives.
    public var draft: String
    /// When each append of the draft landed, oldest first.
    ///
    /// The body dims the words that have just arrived and brings them up to the
    /// card's ink over ``RewriteDraftRamp/duration``. The stream is the only
    /// thing that knows when that was, so it records it as it appends; an empty
    /// table means the draft is not arriving and nothing ramps.
    public var draftChunks: [RewriteDraftChunk]
    /// One line under the body: why a Paste fell back, or that the attempt failed.
    public var note: String?
    /// How the note is drawn.
    public var noteKind: NoteKind
    /// The style a retry of the failed attempt would run, when one could
    /// succeed.
    ///
    /// A refusal the service will repeat, a spent allowance for one, carries no
    /// retry: the strip would offer a click that cannot change the answer. Set
    /// and cleared with the note.
    public var noteRetryStyleID: String?
    /// The application the transcript was delivered into.
    public var destination: String?
    /// The application an explicit paste actually wrote into, when it differs
    /// from the take's destination.
    public var deliveryDestination: String?
    /// Whether the legacy anchored Undo is offered. A cursor paste clears it:
    /// the text and selection that preceded the write are unknown, so offering
    /// Undo would promise a restore that cannot be performed.
    public var canUndo: Bool
    /// Which way the last selection moved, when there was one.
    public var lastNavigation: Navigation?

    public init(
        original: String,
        choices: [RewriteStyle],
        takenAt: Date? = nil,
        phase: Phase = .offered,
        versions: [RewriteVersion]? = nil,
        selectedVersionID: Int = 0,
        draft: String = "",
        draftChunks: [RewriteDraftChunk] = [],
        note: String? = nil,
        noteKind: NoteKind = .failure,
        noteRetryStyleID: String? = nil,
        destination: String? = nil,
        deliveryDestination: String? = nil,
        canUndo: Bool = false,
        lastNavigation: Navigation? = nil
    ) {
        let resolved = versions ?? [RewriteVersion.original(text: original)]
        self.original = original
        self.takenAt = takenAt
        self.choices = choices
        self.phase = phase
        self.versions = resolved.isEmpty
            ? [RewriteVersion.original(text: original)]
            : resolved
        self.selectedVersionID = self.versions.contains { $0.id == selectedVersionID }
            ? selectedVersionID
            : (self.versions.first?.id ?? 0)
        self.draft = draft
        self.draftChunks = draftChunks
        self.note = note
        self.noteKind = noteKind
        self.noteRetryStyleID = noteRetryStyleID
        self.destination = destination
        self.deliveryDestination = deliveryDestination
        self.canUndo = canUndo
        self.lastNavigation = lastNavigation
    }

    /// What this card contributes to the archive, when it contributes.
    ///
    /// `nil` when there is nothing to file: no completed version, or no delivery
    /// to file it under. The instant is the card's own, so the rewrite of a
    /// sentence delivered today is filed today even when the same sentence was
    /// first delivered a week ago.
    public var archiveRecord: RewriteArchiveRecord? {
        guard let takenAt else { return nil }
        let completed = versions.filter { !$0.isOriginal }
        guard !completed.isEmpty else { return nil }
        return RewriteArchiveRecord(text: original, takenAt: takenAt, versions: completed)
    }

    // MARK: - The note

    /// Shows one line under the body, with how it is drawn and what a retry
    /// would run.
    ///
    /// The text, its kind and the style a retry would run are one act: a note
    /// that kept the kind or the retry of the note before it would draw the
    /// failure mark on a sentence that is information, or offer a retry the
    /// service has already answered.
    ///
    /// - Parameters:
    ///   - text: the sentence the card shows.
    ///   - kind: how it is drawn.
    ///   - retryStyleID: the style a retry would run, when one could succeed.
    public mutating func showNote(
        _ text: String,
        kind: NoteKind = .failure,
        retryStyleID: String? = nil
    ) {
        note = text
        noteKind = kind
        noteRetryStyleID = retryStyleID
    }

    /// Takes the note away, with the kind and the retry that described it.
    public mutating func clearNote() {
        note = nil
        noteKind = .failure
        noteRetryStyleID = nil
    }

    // MARK: - The selection

    /// The version the card is showing.
    public var selectedVersion: RewriteVersion {
        versions.first { $0.id == selectedVersionID }
            ?? versions.first
            ?? RewriteVersion.original(text: original)
    }

    /// Where the selected version sits in the list.
    public var selectedIndex: Int {
        versions.firstIndex { $0.id == selectedVersionID } ?? 0
    }

    /// Whether a previous version can be reached.
    public var canGoPrevious: Bool { selectedIndex > 0 }

    /// Whether a later version can be reached.
    public var canGoNext: Bool { selectedIndex < versions.count - 1 }

    /// The body's words: the draft while it arrives, otherwise the selection.
    public var bodyText: String {
        if isStreaming { return draft }
        return selectedVersion.text
    }

    /// The words the body draws, which are the selection until the draft exists.
    ///
    /// A click on a style does not blank the surface: the body keeps the version
    /// the cream pill says the person is reading until the first token lands, and
    /// then it switches to the draft. Drawing an empty body for the first second
    /// of every request took the words away at the moment they were asked about.
    public var visibleBodyText: String {
        if isStreaming, draft.isEmpty { return selectedVersion.text }
        return bodyText
    }

    /// Appends what the service sent, and records when it landed.
    ///
    /// The chunk table is pruned as it grows: an append that is older than the
    /// ramp is drawn in the body's ink whatever this table says, so keeping it
    /// would only make every frame walk a longer list than it can use.
    ///
    /// - Parameters:
    ///   - text: the whole draft as it stands after the append.
    ///   - time: the card's clock when the append happened.
    public mutating func appendDraft(_ text: String, at time: Double) {
        draft = text
        draftChunks.append(RewriteDraftChunk(count: text.count, time: time))
        guard time.isFinite else {
            draftChunks = []
            return
        }
        draftChunks.removeAll { time - $0.time >= RewriteDraftRamp.duration }
    }

    /// Drops the draft and the arrivals that dated it.
    public mutating func clearDraft() {
        draft = ""
        draftChunks = []
    }

    /// Whether a Copy or a Paste may deliver the selection right now.
    public var canDeliverSelected: Bool { !isStreaming }

    /// The latest version a style produced, if it produced one.
    public func latestVersion(styleID: String) -> RewriteVersion? {
        versions.last { $0.styleID == styleID }
    }

    /// How many versions a style produced.
    public func versionCount(styleID: String) -> Int {
        versions.filter { $0.styleID == styleID }.count
    }

    /// Replaces the words of one finished rewrite, leaving every other version
    /// and the original where they are.
    ///
    /// The id belongs to the version the person was editing, not to whichever
    /// one the card happens to show now. A draft is not a version, and the
    /// original is changed by ``rebase(original:)`` instead.
    ///
    /// - Returns: whether the edit was applied.
    @discardableResult
    public mutating func editVersion(id: Int, text: String) -> Bool {
        guard id != 0, !isStreaming,
              let index = versions.firstIndex(where: { $0.id == id })
        else { return false }
        versions[index].text = text
        return true
    }

    // MARK: - Navigation

    /// Selects one version by id, clearing a delivery note from a previous one.
    ///
    /// - Returns: whether the selection moved.
    @discardableResult
    public mutating func select(versionID: Int) -> Bool {
        guard let index = versions.firstIndex(where: { $0.id == versionID }) else {
            return false
        }
        let previous = selectedIndex
        selectedVersionID = versionID
        guard index != previous else { return true }
        lastNavigation = index > previous ? .next : .previous
        dropDeliveryState()
        return true
    }

    /// Selects the version before the current one, stopping at the original.
    ///
    /// - Returns: whether the selection moved.
    @discardableResult
    public mutating func goPrevious() -> Bool {
        guard canGoPrevious else { return false }
        selectedVersionID = versions[selectedIndex - 1].id
        lastNavigation = .previous
        dropDeliveryState()
        return true
    }

    /// Selects the version after the current one, stopping at the last.
    ///
    /// - Returns: whether the selection moved.
    @discardableResult
    public mutating func goNext() -> Bool {
        guard canGoNext else { return false }
        selectedVersionID = versions[selectedIndex + 1].id
        lastNavigation = .next
        dropDeliveryState()
        return true
    }

    /// Selects the original and discards a draft that was not kept.
    public mutating func keepOriginal() {
        selectedVersionID = versions.first?.id ?? 0
        lastNavigation = .previous
        phase = .offered
        clearDraft()
        clearNote()
        dropDeliveryState()
    }

    /// Appends a successful generation and selects it.
    ///
    /// The id is supplied by the caller so an asynchronous request can be tied
    /// to the version it was allowed to create.
    ///
    /// - Returns: the version that was appended.
    @discardableResult
    public mutating func append(
        id: Int,
        style: RewriteStyle,
        text: String
    ) -> RewriteVersion {
        let ordinal = versionCount(styleID: style.id) + 1
        let version = RewriteVersion(
            id: id,
            origin: .style(style.id),
            title: style.title,
            text: text,
            ordinal: ordinal
        )
        versions.append(version)
        selectedVersionID = version.id
        lastNavigation = .next
        phase = .offered
        clearDraft()
        clearNote()
        dropDeliveryState()
        return version
    }

    /// Replaces the original after an inline edit and clears versions built on
    /// the old words. The caller decides whether there were any to clear.
    ///
    /// - Returns: whether older generated versions were discarded.
    @discardableResult
    public mutating func rebase(original text: String) -> Bool {
        let hadVersions = versions.contains { !$0.isOriginal } || isStreaming
        original = text
        versions = [RewriteVersion.original(text: text)]
        selectedVersionID = versions[0].id
        phase = .offered
        clearDraft()
        if hadVersions {
            showNote(Self.rebaseNote, kind: .information)
        } else {
            clearNote()
        }
        deliveryDestination = nil
        canUndo = false
        lastNavigation = nil
        return hadVersions
    }

    /// Clears a delivery outcome when the selection moves away from it.
    private mutating func dropDeliveryState() {
        switch phase {
        case .applied, .copied:
            phase = .offered
            deliveryDestination = nil
        case .offered, .rewriting, .failed:
            break
        }
    }

    // MARK: - What the layer shows

    /// The id of the style the layer is running.
    public var activeStyleID: String? {
        if case .rewriting(let id, _) = phase { return id }
        return nil
    }

    /// The title of the style the layer is running, when one is.
    ///
    /// The status line above the streaming body names the style from the moment
    /// the request is made, before the first token exists: the phase carries the
    /// title the chip row already knows, so nothing has to wait for the network
    /// to say what is being asked for.
    public var activeStyleTitle: String? {
        if case .rewriting(_, let title) = phase { return title }
        return nil
    }

    /// Whether the chip row is drawn.
    public var showsChips: Bool {
        !choices.isEmpty || versions.count > 1
    }

    /// Whether the body is a rewrite rather than the transcript.
    public var showsRewrite: Bool {
        if isStreaming { return true }
        return !selectedVersion.isOriginal
    }

    /// Whether the rewrite is still arriving.
    public var isStreaming: Bool {
        if case .rewriting = phase { return true }
        return false
    }
}
