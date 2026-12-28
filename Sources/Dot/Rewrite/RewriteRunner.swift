import AppKit
import DotCore
import Foundation

/// Runs one rewrite at a time for the transcript card.
///
/// It owns the state machine the card draws: offered, rewriting, failed, and
/// the explicit delivery outcomes. A successful request appends a version; it
/// never writes to another application and it never touches the clipboard. The
/// stream and the explicit Copy or Paste are separate steps on purpose, because
/// each can fail in a way the person has to see.
@MainActor
final class RewriteRunner {
    /// The deadlines of one request.
    struct Timing: Sendable {
        /// How long a request may run in all, in seconds.
        ///
        /// A reasoning model on a cold connection can think for half a minute
        /// before it sends its first token, so the ceiling covers the thinking
        /// as well as the answer. A capped answer that is asked again runs
        /// inside the same deadline, so the retry cannot double the time the
        /// person waits.
        var total: TimeInterval = 45
        /// How long the service may take to show any sign of work, in seconds.
        ///
        /// The wait is measured to the first thing the service sends, which is
        /// an answer token or the reasoning that precedes it: a reasoning model
        /// on a cold connection can think for a while before its first word, and
        /// an attempt that ended in that time would report a service that is
        /// working as one that went quiet. A service that is still answering
        /// when the whole request's ``total`` runs out is ended there instead.
        var firstToken: TimeInterval = 15
        /// How long the failure note stays on the card, in seconds.
        var failureNote: TimeInterval = 3
        /// How long a note that names the reason for a failure stays on the
        /// card, in seconds.
        ///
        /// A refusal and an unreachable service both name something the person
        /// can act on: a spent allowance that resets, a key to replace, a
        /// connection to restore. Three seconds is not enough to read a
        /// sentence that long, and the note is the only place Dot says it.
        var reasonNote: TimeInterval = 8

        static let `default` = Timing()
    }

    /// Called with the layer after every change, and with `nil` when the layer
    /// belongs to a take that is gone.
    var onChange: ((RewriteCard?) -> Void)?

    /// Called once for each batch of edits to a finished version, after the
    /// coalescing delay or when editing ends. The caller writes the history;
    /// the runner never logs the edited words.
    var onVersionEditFlush: ((RewriteCard, RewriteVersion) -> Void)?

    /// What a card must still be for a later answer about one of its pastes to
    /// be written on it: the same take and version, with no rewrite since.
    struct CardIdentity: Equatable {
        let take: Int
        let requests: Int
        let versionID: Int?
    }

    /// The card as it is now.
    var identity: CardIdentity {
        CardIdentity(take: take, requests: requests, versionID: card?.selectedVersionID)
    }

    /// Called when a card Paste's Command-V went out, with the watch of its key,
    /// the version and the card that was clicked.
    var onPasteSent: ((Task<Bool, Never>, RewriteVersion, CardIdentity) -> Void)?

    /// How long a version edit waits for another keystroke before it is saved.
    static let versionEditFlushDelay: TimeInterval = 1.0

    /// One session of editing one finished version.
    private struct VersionEditSession {
        let take: Int
        let versionID: Int
        var lastNonBlankText: String?
    }

    /// The layer the card draws, or `nil` when the take has no rewrite offer.
    private(set) var card: RewriteCard? {
        didSet { onChange?(card) }
    }

    /// The selected version, when the card is showing one.
    var selectedVersion: RewriteVersion? { card?.selectedVersion }
    /// The token of the take the current card belongs to.
    var currentTake: Int { take }

    private let factory: any RewriteProviderFactory
    private let textFields: any TextFieldAccess
    private let copyToClipboard: (String) -> Void
    /// The Command-V the card's Paste sends to the frontmost application.
    private let sendPasteCommand: @MainActor () async -> Bool
    /// Reads the key-down count ahead of a paste, when its key is to be watched.
    private let watchKeyDown: () -> Paste.KeyDownWatch?
    /// Whether Dot may post a synthetic key event.
    private let accessibilityGranted: () -> Bool
    /// The bundle id of a running process, so a paste command never goes to Dot.
    private let bundleIdentifier: (Int32) -> String?
    private let frontmost: () -> Int32?
    private let now: () -> Date
    private let timing: Timing
    /// Dot's own process, so an explicit paste can never write into the HUD.
    private let ownProcessIdentifier: Int32
    /// Dot's own bundle, so a field that belongs to Dot is never a target.
    private let ownBundleIdentifier: String
    /// The name the header shows for the application an explicit paste wrote
    /// into. It is resolved from the live process, never from the take's
    /// original destination.
    private let applicationName: (Int32) -> String?

    /// The application the take was delivered into, when known.
    private var destination: String?
    /// How the take was delivered.
    private var delivery: HUDDelivery = .copied
    /// The insertion the paste made, when Accessibility could read it.
    private var anchor: InsertionAnchor?
    /// Whether the last capture found a password field.
    private var secureFocus = false
    /// The attempt that is running.
    private var attempt: Task<Void, Never>?
    private var phaseBeforeAttempt: RewriteCard.Phase?
    /// The task that enforces the two deadlines.
    private var watchdog: Task<Void, Never>?
    /// The task that clears the notice under the body.
    private var noteTask: Task<Void, Never>?
    /// Which note's countdown is the card's.
    ///
    /// A countdown belongs to its note, not to the attempt: selecting a version
    /// stops the request and leaves the note to its own clock. The token is what
    /// tells a countdown that was replaced or cancelled from the one that is
    /// still the card's, which the attempt's generation cannot do because a
    /// selection advances it too.
    private var noteGeneration = 0
    /// How much of the note's time is left.
    ///
    /// It is the countdown the notice runs on, kept apart from the task so the
    /// pointer can hold the note still and let it go with the time that was
    /// left.
    private var noteCountdown: NoteCountdown?

    /// The countdown of one note under the body.
    private struct NoteCountdown {
        /// When the note clears, on the monotonic clock.
        var deadline: ContinuousClock.Instant
        /// The time left, held while the pointer is inside the strip.
        var held: Duration?
    }
    /// The id the next appended version takes. Version 0 is the original.
    private var nextVersionID = 1
    /// Counts takes, so a late event from an old one can never reach a new card.
    private var take = 0
    /// Counts requests inside a take, so a late event from a cancelled one is
    /// ignored even when the take is still on screen.
    private var generation = 0
    /// Counts the rewrites asked for, and nothing else that stops one.
    private var requests = 0
    /// Whether the service has shown any sign of work in the current request.
    ///
    /// An answer token and the reasoning that can precede it are both work. The
    /// first-token deadline reads this, because a service that is thinking is
    /// alive even when it has not written a word.
    private var sawActivity = false
    /// How many characters of the answer the current request holds.
    ///
    /// It is kept for the log line a deadline writes, so a request that ended
    /// before the answer started can be told from one that was cut mid-answer.
    private var streamedCharacters = 0

    /// The version being edited, tied to the take that offered it.
    private var versionEdit: VersionEditSession?
    /// Whether the current batch has an unsaved edit.
    private var versionEditIsDirty = false
    /// The timer that saves a quiet batch.
    private var versionEditFlushTask: Task<Void, Never>?
    private let versionEditFlushDelay: TimeInterval

    init(
        factory: any RewriteProviderFactory,
        textFields: any TextFieldAccess,
        copy: @escaping (String) -> Void,
        sendPasteCommand: @escaping @MainActor () async -> Bool,
        accessibilityGranted: @escaping () -> Bool = { Paste.accessibilityGranted },
        watchKeyDown: @escaping () -> Paste.KeyDownWatch? = { nil },
        bundleIdentifier: @escaping (Int32) -> String? = {
            NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
        },
        frontmost: @escaping () -> Int32? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        now: @escaping () -> Date = Date.init,
        timing: Timing = .default,
        versionEditFlushDelay: TimeInterval = 1.0,
        ownProcessIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier,
        ownBundleIdentifier: String = Bundle.main.bundleIdentifier ?? "",
        applicationName: @escaping (Int32) -> String? = {
            NSRunningApplication(processIdentifier: $0)?.localizedName
        }
    ) {
        self.factory = factory
        self.textFields = textFields
        self.copyToClipboard = copy
        self.sendPasteCommand = sendPasteCommand
        self.accessibilityGranted = accessibilityGranted
        self.watchKeyDown = watchKeyDown
        self.bundleIdentifier = bundleIdentifier
        self.frontmost = frontmost
        self.now = now
        self.timing = timing
        self.versionEditFlushDelay = versionEditFlushDelay
        self.ownProcessIdentifier = ownProcessIdentifier
        self.ownBundleIdentifier = ownBundleIdentifier
        self.applicationName = applicationName
    }

    /// Whether a finished take would get the chips.
    ///
    /// The caller asks this before the paste, because it is what decides
    /// whether an insertion anchor is captured at all. An install with no chat
    /// service therefore never touches the Accessibility API.
    func offersRewrite(
        for text: String,
        delivery: HUDDelivery,
        configuration: RewriteConfiguration
    ) -> Bool {
        RewriteOffer.shouldOffer(
            rewrite: configuration,
            assistant: factory.assistant,
            hasKey: factory.hasKey(),
            text: text,
            delivery: delivery
        )
    }

    /// The styles the next take's card is expected to offer, before its words exist.
    func expectedStyles(configuration: RewriteConfiguration) -> [RewriteStyle] {
        let available = RewriteOffer.isAvailable(
            rewrite: configuration, assistant: factory.assistant, hasKey: factory.hasKey()
        )
        return available ? configuration.choices : []
    }

    /// Captures where the paste is about to go.
    ///
    /// It has to run immediately before the keystroke: the selected range is
    /// the point the text is inserted at, and asking any later would be reading
    /// a field that already holds the words.
    func captureAnchor(insertedText: String, at date: Date? = nil) -> InsertionAnchor? {
        buildAnchor(from: textFields.focusedField(), insertedText: insertedText, at: date)
    }

    func captureAnchorAsync(insertedText: String, at date: Date? = nil) async -> InsertionAnchor? {
        let field: FocusedTextField?
        if textFields is AccessibilityTextFieldAccess {
            field = await AccessibilityTextFieldAccess.captureFocusedFieldAsync()
        } else {
            field = textFields.focusedField()
        }
        return buildAnchor(from: field, insertedText: insertedText, at: date)
    }

    private func buildAnchor(
        from field: FocusedTextField?,
        insertedText: String,
        at date: Date?
    ) -> InsertionAnchor? {
        secureFocus = false
        guard let field else { return nil }
        if field.isSecure {
            secureFocus = true
            return nil
        }
        let record = InsertionRecord(
            processIdentifier: field.processIdentifier,
            bundleIdentifier: field.bundleIdentifier,
            location: field.selection.location,
            length: insertedText.utf16.count,
            insertedText: insertedText,
            capturedAt: date ?? now()
        )
        return InsertionAnchor(record: record, field: field)
    }

    /// Starts a take: either the versions appear, or the layer is gone.
    ///
    /// The original is version 0 and is never replaced. Starting a take
    /// invalidates every request from the previous one.
    ///
    /// - Parameters:
    ///   - text: the transcript the take produced.
    ///   - delivery: how the transcript was delivered.
    ///   - destination: the application the transcript went to, when known.
    ///   - configuration: the rewrite settings in force.
    ///   - anchor: where the paste inserted the transcript, when it did.
    ///   - saved: the versions the history already holds for this exact text.
    ///     A person who dictates a sentence they have had rewritten before
    ///     keeps those versions rather than erasing them, and the next
    ///     generation takes the id after the last one saved. The card opens on
    ///     the original: the words that were just delivered are what the take
    ///     put in the application, so the saved selection belongs to the history
    ///     click that restores it, not to a fresh dictation.
    /// - Returns: whether the versions were offered.
    @discardableResult
    func begin(
        text: String,
        delivery: HUDDelivery,
        destination: String?,
        configuration: RewriteConfiguration,
        anchor: InsertionAnchor?,
        saved: RewriteSnapshot? = nil,
        at takenAt: Date? = nil
    ) -> Bool {
        endVersionEdit()
        cancelWork()
        // A new take has its own notes: the countdown of the last take's note
        // cannot reach this one.
        cancelNoteCountdown()
        take += 1
        self.destination = destination
        self.delivery = delivery
        self.anchor = anchor
        self.nextVersionID = 1
        let offered = !secureFocus && !(anchor?.field.isSecure ?? false) && offersRewrite(
            for: text,
            delivery: delivery,
            configuration: configuration
        )
        guard offered else {
            card = nil
            return false
        }
        let seeded = Self.seeded(saved, original: text)
        nextVersionID = seeded.nextVersionID
        card = RewriteCard(
            original: text,
            choices: configuration.choices,
            takenAt: takenAt,
            phase: .offered,
            versions: seeded.versions,
            selectedVersionID: 0,
            destination: destination
        )
        return true
    }

    /// Shows the versions a history entry kept, without asking the service.
    ///
    /// This is the history click: the original is already on the clipboard, and
    /// the card shows the version that was selected when the take was left. It
    /// is deliberately independent of whether the rewrite is switched on, set
    /// up or short enough: saved words are reviewable offline, and a card whose
    /// generation choices are empty is read-only. Generation itself still goes
    /// through ``request(_:configuration:)``, so restoring can never bypass the
    /// readiness, enabled and length gates.
    ///
    /// - Parameters:
    ///   - original: the transcript the entry holds.
    ///   - saved: the versions and the selection the entry kept.
    ///   - configuration: the rewrite settings in force now.
    /// - Returns: whether a versioned card was shown.
    @discardableResult
    func restore(
        original: String,
        saved: RewriteSnapshot,
        configuration: RewriteConfiguration,
        at takenAt: Date? = nil
    ) -> Bool {
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        let seeded = Self.seeded(saved, original: text)
        guard seeded.versions.count > 1 else { return false }
        endVersionEdit()
        cancelWork()
        cancelNoteCountdown()
        take += 1
        destination = nil
        delivery = .copied
        anchor = nil
        secureFocus = false
        nextVersionID = seeded.nextVersionID
        card = RewriteCard(
            original: text,
            choices: generationChoices(for: text, configuration: configuration),
            takenAt: takenAt,
            phase: .offered,
            versions: seeded.versions,
            selectedVersionID: seeded.selectedVersionID
        )
        return true
    }

    /// The version list a card starts with when the entry already has versions.
    ///
    /// The original is always rebuilt from the entry's text, so a file cannot
    /// say a different transcript was dictated. A snapshot with nothing
    /// readable left is the same as no snapshot.
    private static func seeded(
        _ saved: RewriteSnapshot?,
        original: String
    ) -> (versions: [RewriteVersion], selectedVersionID: Int, nextVersionID: Int) {
        let originalVersion = RewriteVersion.original(text: original)
        guard let normalized = saved?.normalized(), !normalized.versions.isEmpty else {
            return ([originalVersion], 0, 1)
        }
        return (
            [originalVersion] + normalized.versions,
            normalized.selectedVersionID,
            normalized.nextVersionID
        )
    }

    /// The styles this transcript may be rewritten with right now.
    ///
    /// The saved versions are reviewed whatever this says; it only decides
    /// which chips can start a request. It is the same test a fresh take uses,
    /// so a restored card cannot offer a style a new dictation would not.
    private func generationChoices(
        for text: String,
        configuration: RewriteConfiguration
    ) -> [RewriteStyle] {
        RewriteOffer.shouldOffer(
            rewrite: configuration,
            assistant: factory.assistant,
            hasKey: factory.hasKey(),
            text: text,
            delivery: .copied
        ) ? configuration.choices : []
    }

    /// Forgets the layer, with no note and no attempt left running.
    func reset() {
        endVersionEdit()
        cancelWork()
        cancelNoteCountdown()
        take += 1
        anchor = nil
        secureFocus = false
        destination = nil
        delivery = .copied
        nextVersionID = 1
        card = nil
    }

    /// A style chip was clicked.
    ///
    /// An existing style selects its latest version: nothing is generated by
    /// changing the review. A style that has never run starts one request. The
    /// rerun affordance is the only way to ask for another version of a style
    /// that already has one.
    func selectStyle(_ style: RewriteStyle, configuration: RewriteConfiguration) {
        guard let current = card,
              configuration.style(for: style.id) != nil
        else { return }
        if current.isStreaming, current.activeStyleID == style.id {
            cancelStream()
            return
        }
        if let latest = current.latestVersion(styleID: style.id) {
            select(versionID: latest.id)
        } else {
            request(style, configuration: configuration)
        }
    }

    /// Runs a style, always appending another version.
    func choose(_ style: RewriteStyle, configuration: RewriteConfiguration) {
        request(style, configuration: configuration)
    }

    /// Runs the selected version's style again, appending a new version.
    ///
    /// A restored version may name a style the person has since removed, or one
    /// that cannot run right now. The version stays reviewable and the arrows
    /// still reach it; the rerun says why it cannot ask again instead of
    /// inventing an instruction for a style that is gone. Both sentences are
    /// information rather than a failure: no attempt was made and nothing
    /// answered, so the note carries the information glyph and the same three
    /// seconds as a failed rerun.
    func rerun(configuration: RewriteConfiguration) {
        guard let current = card,
              current.canDeliverSelected,
              let styleID = current.selectedVersion.styleID
        else { return }
        guard let style = current.choices.first(where: { $0.id == styleID }) else {
            // A style the settings no longer name is gone; a style that is
            // named but cannot run right now is a different sentence.
            showNote(
                configuration.style(for: styleID) == nil
                    ? Self.unavailableStyleNote
                    : Self.unavailableNowNote,
                kind: .information
            )
            Log.shared.info("rewrite.rerun.unavailable", ["style": .string(styleID)])
            return
        }
        request(style, configuration: configuration)
    }

    /// Selects a version by id. It stops any request that was running and
    /// changes nothing outside the card.
    func select(versionID: Int) {
        guard card?.versions.contains(where: { $0.id == versionID }) == true else { return }
        endVersionEdit()
        cancelWork()
        settleDraft()
        card?.select(versionID: versionID)
    }

    /// Selects the version before the current one.
    func selectPrevious() {
        guard card?.canGoPrevious == true else { return }
        endVersionEdit()
        cancelWork()
        settleDraft()
        card?.goPrevious()
    }

    /// Selects the version after the current one.
    func selectNext() {
        guard card?.canGoNext == true else { return }
        endVersionEdit()
        cancelWork()
        settleDraft()
        card?.goNext()
    }

    /// Stops the stream and leaves the versions that already exist.
    func cancelStream() {
        guard card?.isStreaming == true else { return }
        cancelWork()
        card?.phase = .offered
        card?.draft = ""
        clearNote()
    }

    // MARK: - Editing a finished version

    /// Starts editing one finished version of the current take.
    ///
    /// The take and the version id are captured here. An edit that arrives
    /// after the take has been replaced or the card has gone is ignored, so a
    /// late keystroke from a dismissed card cannot land on a new one.
    @discardableResult
    func beginVersionEdit(versionID: Int) -> Bool {
        beginVersionEdit(take: take, versionID: versionID)
    }

    /// Starts editing a version of one named take, rejecting a token from a
    /// take that has since been replaced.
    @discardableResult
    func beginVersionEdit(take: Int, versionID: Int) -> Bool {
        guard take == self.take,
              let current = card,
              !current.isStreaming,
              versionID != 0,
              current.selectedVersionID == versionID
        else { return false }
        // A second click in the same field must not seed the session from a
        // blank that an earlier session had not yet restored.
        if let session = versionEdit,
           session.take == take,
           session.versionID == versionID { return true }
        endVersionEdit()
        guard let version = card?.versions.first(where: { $0.id == versionID }) else { return false }
        versionEdit = VersionEditSession(
            take: take,
            versionID: versionID,
            lastNonBlankText: version.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : version.text
        )
        return true
    }

    /// Applies one keystroke to the session's version.
    @discardableResult
    func editVersion(_ text: String) -> Bool {
        guard let session = versionEdit else { return false }
        return editVersion(take: session.take, versionID: session.versionID, text: text)
    }

    /// Applies a keystroke only when its take and id match the active session
    /// and the card still shows that version. A late callback is a no-op.
    @discardableResult
    func editVersion(take: Int, versionID: Int, text: String) -> Bool {
        guard let session = versionEdit,
              session.take == take,
              session.versionID == versionID,
              self.take == take,
              var current = card,
              current.selectedVersionID == versionID,
              !current.isStreaming,
              current.editVersion(id: versionID, text: text)
        else { return false }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            versionEdit?.lastNonBlankText = text
        }
        versionEditIsDirty = true
        card = current
        scheduleVersionEditFlush()
        return true
    }

    /// Ends editing, restores the last non-blank words when the field was
    /// emptied, and writes the batch immediately.
    func endVersionEdit() {
        guard let session = versionEdit else { return }
        if session.take == take,
           var current = card,
           let version = current.versions.first(where: { $0.id == session.versionID }),
           version.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let fallback = session.lastNonBlankText,
           current.editVersion(id: session.versionID, text: fallback) {
            versionEditIsDirty = true
            card = current
        }
        flushVersionEdit()
        versionEdit = nil
    }

    /// Whether this batch has an edit the history has not written yet.
    var isVersionEditPending: Bool { versionEditIsDirty }

    private func scheduleVersionEditFlush() {
        versionEditFlushTask?.cancel()
        let capturedTake = take
        let delay = versionEditFlushDelay
        versionEditFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled, self.take == capturedTake else { return }
            self.flushVersionEdit()
        }
    }

    private func flushVersionEdit() {
        versionEditFlushTask?.cancel()
        versionEditFlushTask = nil
        guard versionEditIsDirty,
              let session = versionEdit,
              session.take == take,
              var current = card,
              let version = current.versions.first(where: { $0.id == session.versionID })
        else {
            versionEditIsDirty = false
            return
        }
        versionEditIsDirty = false
        // A quiet flush must not hand a blank field to history: the snapshot
        // would drop the version and its selection. Save the last non-blank
        // words in a copy and leave the live field blank until editing ends.
        if version.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let fallback = session.lastNonBlankText,
           current.editVersion(id: version.id, text: fallback) {
            current.versions.first { $0.id == version.id }.map { saved in
                Log.shared.info("rewrite.version.edited", [
                    "version": .int(saved.id),
                    "style": .string(saved.styleID ?? "original"),
                    "characters": .int(saved.text.count),
                ])
                onVersionEditFlush?(current, saved)
            }
            return
        }
        Log.shared.info("rewrite.version.edited", [
            "version": .int(version.id),
            "style": .string(version.styleID ?? "original"),
            "characters": .int(version.text.count),
        ])
        onVersionEditFlush?(current, version)
    }

    /// The words a Copy or Paste delivers, even while the field is blank.
    ///
    /// A blank edit is temporary: the last non-blank words are what the person
    /// meant to keep, and they are restored when editing ends. A delivery in
    /// between must use the same words.
    private func deliveryText(for version: RewriteVersion) -> String {
        let fallback = versionEdit?.take == take && versionEdit?.versionID == version.id
            ? versionEdit?.lastNonBlankText
            : nil
        if version.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let fallback { return fallback }
        return version.text
    }

    /// The version a click named, checked against the current card and take.
    ///
    /// The words are resolved here, inside the runner; the button's text is
    /// only a check on the older text-based callers.
    private func deliveryContext(
        versionID: Int,
        take: Int,
        matching text: String? = nil
    ) -> (card: RewriteCard, version: RewriteVersion, words: String)? {
        guard take == self.take,
              let current = card,
              current.canDeliverSelected,
              current.selectedVersionID == versionID,
              let version = current.versions.first(where: { $0.id == versionID })
        else { return nil }
        let words = deliveryText(for: version)
        if let text,
           text != words,
           !(version.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
             && text == version.text) {
            return nil
        }
        return (current, version, words)
    }

    // MARK: - Explicit delivery

    /// Copies the selected version and leaves every other one where it is.
    ///
    /// - Parameter text: the words the button was drawn against, so a click can
    ///   never copy a different version than the one it named.
    /// - Returns: whether the clipboard was written.
    @discardableResult
    func copySelected(_ requestedText: String) -> Bool {
        guard let current = card else { return false }
        return copySelected(versionID: current.selectedVersion.id, take: take, matching: requestedText)
    }

    /// Copies the version and take the button named, resolving the words here.
    @discardableResult
    func copySelected(versionID: Int, take: Int) -> Bool {
        copySelected(versionID: versionID, take: take, matching: nil)
    }

    private func copySelected(versionID: Int, take: Int, matching: String?) -> Bool {
        guard let context = deliveryContext(versionID: versionID, take: take, matching: matching)
        else { return false }
        endVersionEdit()
        copyToClipboard(context.words)
        card?.phase = .copied(versionID: context.version.id)
        clearNote()
        Log.shared.info("rewrite.version.copied", [
            "version": .int(context.version.id),
            "style": .string(context.version.styleID ?? "original"),
            "characters": .int(context.words.count),
        ])
        return true
    }

    /// What one Paste click did.
    enum RewriteDeliveryOutcome: Equatable, Sendable {
        /// The version went out as Command-V to the frontmost application.
        case pastedByCommand
        /// The version went to the clipboard instead.
        case fallbackCopied
        /// The click named no version the card is showing.
        case ignored
    }

    /// Sends the selected version to the frontmost application.
    ///
    /// - Returns: `true` when Command-V went out to the frontmost application;
    ///   a clipboard fallback returns `false`.
    @discardableResult
    func pasteSelected(_ requestedText: String) async -> Bool {
        await pasteSelectedOutcome(requestedText) == .pastedByCommand
    }

    /// Pastes the version and take the button named, resolving the words here.
    ///
    /// A Paste click is an explicit act, so it targets whatever is frontmost at
    /// that moment, not the insertion of the previous dictation. It always
    /// delivers the way the plain Paste hotkey and auto-paste do: the version
    /// goes on the clipboard and Command-V is sent to the frontmost
    /// application. Nothing is written into a text field through Accessibility
    /// and nothing is read back, so the card reports the paste the way a posted
    /// keystroke is reported: the phase `.applied`, the header
    /// PASTED INTO <app> or REWRITTEN IN <app>.
    ///
    /// The command is withheld, and the version only copied to the clipboard,
    /// when Dot has no Accessibility permission (`accessibility_missing`), no
    /// application is frontmost (`no_frontmost_app`), the frontmost application
    /// is Dot (`dot_frontmost`), the focused element is secure
    /// (`focused_secure`) or is owned by a process other than the frontmost one
    /// (`focus_in_other_app`). A Command-V that cannot be sent falls back the
    /// same way (`command_failed`), since the words are already on the
    /// clipboard.
    ///
    /// Every fallback puts the version on the clipboard and logs its reason,
    /// and the card shows the note too unless it has moved on to another take
    /// or version by the time the paste returns. Nothing is retried. A
    /// Command-V that went out and was never counted is taken back later,
    /// through ``pasteWasRefused(_:sameTake:onCard:ownsClipboard:)``
    /// (`post_refused`).
    ///
    /// - Returns: what the click did: a Command-V, a clipboard fallback, or
    ///   nothing when the click named no version.
    @discardableResult
    func pasteSelectedOutcome(versionID: Int, take: Int) async -> RewriteDeliveryOutcome {
        await pasteSelectedOutcome(versionID: versionID, take: take, matching: nil)
    }

    /// Sends the selected version to the frontmost application and
    /// distinguishes a sent command from a clipboard fallback or no-op.
    @discardableResult
    func pasteSelectedOutcome(_ requestedText: String) async -> RewriteDeliveryOutcome {
        guard let current = card else { return .ignored }
        return await pasteSelectedOutcome(
            versionID: current.selectedVersion.id,
            take: take,
            matching: requestedText
        )
    }

    /// Sends the version and take the button named, matching the button's text.
    private func pasteSelectedOutcome(
        versionID: Int,
        take: Int,
        matching: String?
    ) async -> RewriteDeliveryOutcome {
        guard let context = deliveryContext(versionID: versionID, take: take, matching: matching)
        else { return .ignored }
        let text = context.words
        let selected = context.version
        endVersionEdit()

        return await pasteByCommand(text, version: selected, take: take)
    }

    /// Puts the version on the clipboard and sends Command-V to the frontmost
    /// application.
    ///
    /// This is the card Paste's only delivery, whether or not the application
    /// exposes a readable text field: it mirrors the plain Paste hotkey and
    /// auto-paste, and reports the paste as sent by command, not as a verified
    /// write. Every refusal falls back to the clipboard before a key event is
    /// created.
    private func pasteByCommand(
        _ text: String,
        version: RewriteVersion,
        take: Int
    ) async -> RewriteDeliveryOutcome {
        guard accessibilityGranted() else {
            fallBackToClipboard(
                text,
                version: version,
                note: RewriteCard.pasteFailedNote,
                reason: "accessibility_missing"
            )
            return .fallbackCopied
        }
        guard let frontmostIdentifier = frontmost() else {
            fallBackToClipboard(
                text,
                version: version,
                note: RewriteCard.pasteFailedNote,
                reason: "no_frontmost_app"
            )
            return .fallbackCopied
        }
        if frontmostIdentifier == ownProcessIdentifier
            || (!ownBundleIdentifier.isEmpty
                && bundleIdentifier(frontmostIdentifier) == ownBundleIdentifier) {
            fallBackToClipboard(
                text,
                version: version,
                note: RewriteCard.pasteFailedNote,
                reason: "dot_frontmost"
            )
            return .fallbackCopied
        }
        if let owner = textFields.focusedElementOwner() {
            if owner.isSecure {
                fallBackToClipboard(
                    text,
                    version: version,
                    note: RewriteCard.pasteFailedNote,
                    reason: "focused_secure"
                )
                return .fallbackCopied
            }
            if owner.processIdentifier != frontmostIdentifier {
                fallBackToClipboard(
                    text,
                    version: version,
                    note: RewriteCard.pasteFailedNote,
                    reason: "focus_in_other_app"
                )
                return .fallbackCopied
            }
        }

        // The words have to be on the clipboard before the keystroke is posted,
        // because that is how the cursor receives them.
        copyToClipboard(text)
        let clicked = CardIdentity(take: take, requests: requests, versionID: version.id)
        let watch = watchKeyDown()
        guard await sendPasteCommand() else {
            // The words are already on the clipboard: only the card is left to
            // tell the person the paste did not go out, and only while that
            // card is still the one the click was made on.
            if take == self.take, card?.selectedVersionID == version.id {
                showClipboardFallback(
                    version: version,
                    note: RewriteCard.pasteFailedNote,
                    reason: "command_failed"
                )
            } else {
                logFallback(version: version, reason: "command_failed", cardChanged: true)
            }
            return .fallbackCopied
        }
        if let watch { onPasteSent?(watch(), version, clicked) }

        let logged: [String: LogValue] = [
            "version": .int(version.id),
            "style": .string(version.styleID ?? "original"),
            "characters": .int(text.count),
        ]
        // The command was in flight while the card could change under it: the
        // words went out, and this card is no longer the one to report it on.
        guard take == self.take, card?.selectedVersionID == version.id else {
            var fields = logged
            fields["reason"] = .string("card_changed")
            Log.shared.info("rewrite.version.pastedByCommand", fields)
            return .pastedByCommand
        }
        card?.phase = .applied(versionID: version.id)
        clearNote()
        card?.canUndo = false
        card?.deliveryDestination = applicationName(frontmostIdentifier)
        Log.shared.info("rewrite.version.pastedByCommand", logged)
        return .pastedByCommand
    }

    /// Says that a version reported pasted was only copied, because macOS did
    /// not count its Command-V. Without `onCard` the card has moved on and no
    /// note is shown; while it is still of the `sameTake`, neither its phase
    /// nor the one a rewrite asked since goes back to on Not Now may go on
    /// saying pasted. A version edited since is copied again, unless the edit is
    /// still open or something newer is on the clipboard (`ownsClipboard`
    /// false).
    func pasteWasRefused(
        _ version: RewriteVersion,
        sameTake: Bool,
        onCard: Bool,
        ownsClipboard: Bool
    ) {
        guard onCard else {
            if sameTake {
                let claim = RewriteCard.Phase.applied(versionID: version.id)
                let copy = RewriteCard.Phase.copied(versionID: version.id)
                if phaseBeforeAttempt == claim { phaseBeforeAttempt = copy }
                if card?.phase == claim { card?.phase = copy }
            }
            logFallback(version: version, reason: "post_refused", cardChanged: true)
            return
        }
        if ownsClipboard, versionEdit == nil,
           let shown = card?.selectedVersion, shown.text != version.text {
            copyToClipboard(deliveryText(for: shown))
        }
        card?.deliveryDestination = nil
        showClipboardFallback(
            version: version, note: RewriteCard.pasteFailedNote, reason: "post_refused"
        )
    }

    /// Puts the transcript back through the anchor the paste used.
    ///
    /// A refusal is not an error the person has to act on: the original goes on
    /// the clipboard and the card selects it again.
    func undo() {
        guard let current = card, current.canUndo, let anchor else { return }
        cancelWork()
        switch replace(anchor: anchor, with: current.original) {
        case .replace:
            card?.phase = .offered
            card?.draft = ""
            clearNote()
            card?.canUndo = false
            card?.select(versionID: 0)
        case .clipboardOnly(let reason):
            Log.shared.warn("rewrite.undo.clipboard", ["reason": .string(reason.rawValue)])
            copyToClipboard(current.original)
            card?.phase = .offered
            card?.draft = ""
            clearNote()
            card?.canUndo = false
            card?.select(versionID: 0)
        }
    }

    /// Rebases the layer after an inline edit.
    ///
    /// An edit changes the words every version was built from, so the versions
    /// are cleared rather than left to be fed stale text. The card says so in
    /// one line. An edit is an explicit act, unlike copying or navigating.
    func rebaseOriginal(_ text: String) {
        guard var current = card else { return }
        endVersionEdit()
        cancelWork()
        // The rebase note replaces whatever note was there and is not on a
        // countdown: a countdown still running would take the new note away.
        cancelNoteCountdown()
        anchor = nil
        nextVersionID = 1
        current.rebase(original: text)
        card = current
    }

    // MARK: - The stream

    /// Runs one request against the original, never against a previous version.
    ///
    /// The gate is asked again here rather than trusted from the chip that was
    /// drawn: a card can outlive the settings it was built under, and a request
    /// must not start for a style that is switched off, has no key, or is
    /// longer than the service accepts.
    private func request(_ style: RewriteStyle, configuration: RewriteConfiguration) {
        endVersionEdit()
        guard let current = card,
              configuration.style(for: style.id) != nil,
              generationChoices(for: current.original, configuration: configuration)
                  .contains(where: { $0.id == style.id })
        else { return }
        cancelWork()
        cancelNoteCountdown()
        generation += 1
        requests += 1
        let token = generation
        let takeToken = take
        phaseBeforeAttempt = current.phase
        sawActivity = false
        streamedCharacters = 0
        // One assignment, one change: the card goes from idle to running in a
        // single step, so the HUD is told once rather than once per field.
        var running = current
        running.phase = .rewriting(styleID: style.id, title: style.title)
        running.draft = ""
        running.clearNote()
        running.lastNavigation = nil
        card = running
        attempt = Task { [weak self] in
            await self?.run(
                style: style,
                text: current.original,
                token: token,
                take: takeToken
            )
        }
        watch(token: token, take: takeToken)
    }

    /// Enforces the two deadlines of a request.
    ///
    /// The first is the wait for any sign of work, so a service that reasons
    /// before it answers keeps the attempt alive and only silence fails it. The
    /// second is the whole request's budget, and it ends an attempt that is
    /// still streaming. Both report the cause and show the same note.
    private func watch(token: Int, take takeToken: Int) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            guard let self else { return }
            let start = ContinuousClock.now
            try? await Task.sleep(for: .seconds(self.timing.firstToken))
            guard !Task.isCancelled,
                  self.generation == token,
                  self.take == takeToken
            else { return }
            guard self.sawActivity else {
                self.failDeadline(
                    reason: "first_token_timeout",
                    elapsed: ContinuousClock.now - start
                )
                return
            }
            let remaining = max(0, self.timing.total - self.timing.firstToken)
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled,
                  self.generation == token,
                  self.take == takeToken,
                  self.card?.isStreaming == true
            else { return }
            self.failDeadline(reason: "total_timeout", elapsed: ContinuousClock.now - start)
        }
    }

    /// Reports a request a deadline ended and shows the note for it.
    ///
    /// The line says which deadline fired, the style, the model, how long the
    /// request ran and how far the answer got. It never carries the text: the
    /// log is a file on disk that outlives the take.
    private func failDeadline(reason: String, elapsed: Duration) {
        let styleID = card?.activeStyleID
        Log.shared.warn("rewrite.attempt.failed", [
            "reason": .string(reason),
            "style": .string(styleID ?? "none"),
            "model": .string(factory.model()),
            // Milliseconds, the same readings the HUD's own timing lines write.
            "elapsed_ms": .double(elapsed / .milliseconds(1)),
            "characters": .int(streamedCharacters),
        ])
        // A deadline is Dot's own clock running out, not an answer about the
        // request, so the same style may be asked again.
        fail(note: RewriteCard.failureNote, retryStyleID: styleID)
    }

    /// Why an attempt produced no version.
    ///
    /// The causes are kept apart because they send the person looking in
    /// different places: Dot's own cap, the service's token ceiling, and a
    /// connection that ended without the answer's end are three different
    /// problems, and only two of them are a cut-off answer.
    enum IncompleteAnswer {
        /// Dot stopped reading at its own cap.
        case outputCap
        /// The service reported its token ceiling.
        case providerLength
        /// The service suppressed the answer.
        case contentFilter
        /// The service asked for a tool a rewrite never offers.
        case toolCalls
        /// A stop reason this build does not know.
        case unexpectedStop
        /// The stream ended without a `.done`.
        case missingStop

        /// The sentence the card shows.
        var note: String {
            switch self {
            case .outputCap, .providerLength: RewriteCard.truncationNote
            case .contentFilter, .toolCalls, .unexpectedStop, .missingStop: RewriteCard.failureNote
            }
        }

        /// Whether asking the same style again could answer differently.
        ///
        /// A cut-off answer and a stream that ended early may come out
        /// differently the next time. A content filter and a tool call are the
        /// model's answer about this request rather than a failure to answer
        /// it, so a retry would be sent to the same end and is not offered.
        var offersRetry: Bool {
            switch self {
            case .outputCap, .providerLength, .unexpectedStop, .missingStop: true
            case .contentFilter, .toolCalls: false
            }
        }

        /// The name the log line carries.
        var reason: String {
            switch self {
            case .outputCap: "client_cap"
            case .providerLength: "provider_length"
            case .contentFilter: "content_filter"
            case .toolCalls: "tool_calls"
            case .unexpectedStop: "unexpected_stop"
            case .missingStop: "missing_stop"
            }
        }

        /// The cause of an attempt with nothing to keep, or `nil` when the
        /// model finished its answer on its own.
        static func of(stop: ChatStopReason?, hitCap: Bool) -> IncompleteAnswer? {
            if hitCap { return .outputCap }
            guard let stop else { return .missingStop }
            switch stop {
            case .endTurn: return nil
            case .length: return .providerLength
            case .contentFilter: return .contentFilter
            case .toolCalls: return .toolCalls
            case .other: return .unexpectedStop
            }
        }
    }

    /// What one streaming attempt produced.
    private struct AttemptOutput {
        /// The text the attempt accumulated. A capped attempt holds the prefix
        /// it kept.
        var text: String
        /// The stop reason the service sent, when it sent one.
        var stop: ChatStopReason?
        /// Whether Dot stopped reading at its own cap.
        var hitCap: Bool
    }

    /// The highest output cap a retry may use, in characters.
    static let maximumAttemptCharacters = 16_000

    /// The cap a retry uses: twice the attempt's own cap, never above the
    /// ceiling.
    ///
    /// It is `nil` when the ceiling leaves no room to raise the cap, so a take
    /// whose first cap already reached it is not asked again under the same
    /// limit.
    static func retryLimit(after limit: Int) -> Int? {
        let doubled = limit > maximumAttemptCharacters / 2
            ? maximumAttemptCharacters
            : limit * 2
        return doubled > limit ? doubled : nil
    }

    /// Runs the attempts of one request and keeps the answer that finished.
    ///
    /// Dot's own cap is the only cause a retry can answer, so a capped attempt
    /// is asked once more with a cap twice as long before the card reports that
    /// the answer was cut off. Every other incomplete answer is final: a token
    /// ceiling, a suppression, a tool call or a stream that ended without a stop
    /// reason is not made better by reading more.
    private func run(
        style: RewriteStyle,
        text: String,
        token: Int,
        take takeToken: Int
    ) async {
        do {
            var limit = RewritePrompt.outputLimit(inputCharacters: text.count, style: style)
            var retried = false
            while true {
                guard let attempt = try await streamAttempt(
                    style: style,
                    text: text,
                    limit: limit,
                    token: token,
                    take: takeToken
                ) else { return }
                // A capped answer and an answer the service cut short are both
                // incomplete. Neither becomes a version and neither is silently
                // presented as finished.
                guard let incomplete = IncompleteAnswer.of(
                    stop: attempt.stop,
                    hitCap: attempt.hitCap
                ) else {
                    // The only answer left is one the model finished on its own.
                    finish(
                        style: style,
                        text: attempt.text,
                        token: token,
                        take: takeToken
                    )
                    return
                }
                if case .outputCap = incomplete,
                   !retried,
                   let raised = Self.retryLimit(after: limit) {
                    Log.shared.warn("rewrite.attempt.retried", [
                        "style": .string(style.id),
                        "previous_limit": .int(limit),
                        "limit": .int(raised),
                        "characters": .int(attempt.text.count),
                    ])
                    retried = true
                    limit = raised
                    continue
                }
                fail(
                    note: incomplete.note,
                    reason: incomplete.reason,
                    stop: attempt.stop,
                    style: style,
                    characters: attempt.text.count,
                    limit: limit,
                    offersRetry: incomplete.offersRetry
                )
                return
            }
        } catch {
            guard generation == token, take == takeToken, !Task.isCancelled else { return }
            if error is RewriteAccessDeferredError {
                // Not Now is a choice, not a failed rewrite. The card goes back
                // to the phase it held before the attempt, with no note and no
                // error line.
                cancelWork()
                card?.phase = phaseBeforeAttempt ?? .offered
                card?.draft = ""
                return
            }
            Log.shared.warn(
                "rewrite.attempt.failed",
                Self.failureFields(for: error, style: style.id, model: factory.model())
            )
            fail(
                note: RewriteCard.refusalNote(for: error),
                retryStyleID: Self.retryStyleID(for: error, style: style),
                duration: noteDuration(for: error)
            )
        }
    }

    /// The style a retry of a failed attempt would run, when one could succeed.
    ///
    /// A service Dot never reached, an answer that never came and a service
    /// that failed on its own side may all answer the next time; a refusal of
    /// the request itself, a spent allowance or a key the service does not
    /// accept, will be refused again, so its note offers no retry to click.
    ///
    /// - Parameters:
    ///   - error: what the attempt threw.
    ///   - style: the style the attempt was running.
    /// - Returns: the style's id, or `nil` when a retry could not succeed.
    private static func retryStyleID(for error: Error, style: RewriteStyle) -> String? {
        guard let error = error as? ProviderError else { return style.id }
        switch error {
        case .rejected(let status, _):
            return status >= 500 || status == 408 ? style.id : nil
        case .transport, .unavailable, .missingCredential, .invalidResponse, .noSpeech, .unsupported:
            return style.id
        }
    }

    /// The fields of the `rewrite.attempt.failed` line for an attempt that threw.
    ///
    /// The reason is the kind of failure, and the detail is what the service
    /// said, redacted, flattened and capped for every kind of failure; an error
    /// Dot did not raise contributes only its own type, because a message from
    /// somewhere else is not a sentence a rewrite can be explained with. The
    /// transcript and the rewrite are never in it: the log is a file on disk
    /// that outlives the take.
    ///
    /// - Parameters:
    ///   - error: what the attempt threw.
    ///   - style: the id of the style that was running.
    ///   - model: the model the attempt asked for.
    /// - Returns: the fields of the log line.
    static func failureFields(
        for error: Error,
        style: String,
        model: String
    ) -> [String: LogValue] {
        var fields: [String: LogValue] = [
            "style": .string(style),
            "model": .string(model),
        ]
        guard let providerError = error as? ProviderError else {
            fields["reason"] = .string("error")
            setDetail(String(describing: type(of: error)), in: &fields)
            return fields
        }
        switch providerError {
        case .rejected(let status, let message):
            fields["reason"] = .string("rejected")
            fields["status"] = .int(status)
            setDetail(message, in: &fields)
        case .transport(let detail):
            fields["reason"] = .string("transport")
            setDetail(detail, in: &fields)
        case .missingCredential(let detail):
            fields["reason"] = .string("missing_credential")
            setDetail(detail, in: &fields)
        case .invalidResponse(let detail):
            fields["reason"] = .string("invalid_response")
            setDetail(detail, in: &fields)
        case .unavailable(let detail):
            fields["reason"] = .string("unavailable")
            setDetail(detail, in: &fields)
        case .unsupported(let detail):
            fields["reason"] = .string("unsupported")
            setDetail(detail, in: &fields)
        case .noSpeech:
            fields["reason"] = .string("no_speech")
        }
        return fields
    }

    /// Writes one sanitized detail into the fields, or leaves it out when there
    /// is nothing to say.
    ///
    /// Every detail is a message a service, a transport or a proxy sent back,
    /// and any of them can repeat a credential it was sent. The redaction, the
    /// flattening and the cap are the same ones a refusal's message gets.
    ///
    /// - Parameters:
    ///   - detail: the message the failure came with.
    ///   - fields: the fields of the log line.
    private static func setDetail(_ detail: String?, in fields: inout [String: LogValue]) {
        guard let clean = ProviderErrorText.sanitized(detail) else { return }
        fields["detail"] = .string(clean)
    }

    /// How long the note for a failed attempt stays on the card, in seconds.
    ///
    /// A refusal and an unreachable service get the longer reading: both name
    /// something the person can act on. Every other note keeps the failure
    /// note's own time.
    private func noteDuration(for error: Error) -> TimeInterval {
        guard let error = error as? ProviderError else { return timing.failureNote }
        switch error {
        case .rejected, .transport: return timing.reasonNote
        case .unavailable, .missingCredential, .invalidResponse, .noSpeech, .unsupported:
            return timing.failureNote
        }
    }

    /// Streams one attempt and returns what it produced.
    ///
    /// It returns `nil` when the attempt is no longer the current one: a newer
    /// request, a new take or a gone card has already made its events stale.
    /// The cap is enforced by leaving the stream, not by leaving the switch: a
    /// `break` inside a case would go on reading a service that is still
    /// sending, and the attempt would sit there until a deadline ended it.
    private func streamAttempt(
        style: RewriteStyle,
        text: String,
        limit: Int,
        token: Int,
        take takeToken: Int
    ) async throws -> AttemptOutput? {
        try Task.checkCancellation()
        guard generation == token, take == takeToken, card != nil else { return nil }
        let provider = try await factory.makeProvider(temperature: RewritePrompt.temperature)
        guard generation == token, take == takeToken, card != nil else { return nil }
        let model = factory.model()
        Log.shared.info("rewrite.attempt.started", [
            "style": .string(style.id),
            "input": .int(text.count),
            "limit": .int(limit),
            "model": .string(model),
        ])
        var accumulated = ""
        var stop: ChatStopReason?
        var hitCap = false
        let stream = provider.stream(
            messages: RewritePrompt.messages(for: style, text: text),
            tools: [],
            model: model
        )
        streamLoop: for try await event in stream {
            try Task.checkCancellation()
            guard generation == token, take == takeToken, card != nil else { return nil }
            switch event {
            case .thinking:
                // A service that reasons before it answers is working, and it
                // has sent no word of the answer, so only the deadlines' first
                // reading changes.
                sawActivity = true
            case .textDelta(let delta):
                sawActivity = true
                // An answer that ends exactly at the cap is a whole answer,
                // so only a delta that would pass it is a cut. A service
                // that stops at the cap still sends `.done(.endTurn)`.
                if accumulated.count + delta.count > limit {
                    accumulated = String((accumulated + delta).prefix(limit))
                    streamedCharacters = accumulated.count
                    hitCap = true
                    card?.appendDraft(accumulated, at: CACurrentMediaTime())
                    break streamLoop
                }
                accumulated += delta
                streamedCharacters = accumulated.count
                // The append carries the reading of the clock it landed on, so
                // the body can bring the newest words up to the card's ink
                // without a timer of its own.
                card?.appendDraft(accumulated, at: CACurrentMediaTime())
            case .done(let reason):
                stop = reason
            case .toolCall, .usage:
                continue
            }
        }
        try Task.checkCancellation()
        guard generation == token, take == takeToken else { return nil }
        return AttemptOutput(text: accumulated, stop: stop, hitCap: hitCap)
    }

    /// Keeps a finished rewrite as a version.
    private func finish(
        style: RewriteStyle,
        text: String,
        token: Int,
        take takeToken: Int
    ) {
        guard generation == token,
              take == takeToken
        else { return }
        let output = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty else {
            Log.shared.warn("rewrite.attempt.failed", [
                "reason": .string("empty_answer"),
                "style": .string(style.id),
                "model": .string(factory.model()),
            ])
            // The service answered and had nothing to say: asking again is the
            // one thing the person can do about it.
            fail(note: RewriteCard.failureNote, retryStyleID: style.id)
            return
        }
        cancelWork()
        appendVersion(style: style, text: output)
    }

    private func appendVersion(style: RewriteStyle, text: String) {
        guard var current = card else { return }
        let id = nextVersionID
        nextVersionID += 1
        current.append(id: id, style: style, text: text)
        card = current
    }

    /// Clears a running draft after a selection change.
    private func settleDraft() {
        guard var current = card, current.isStreaming else { return }
        current.phase = .offered
        current.draft = ""
        current.clearNote()
        card = current
    }

    /// Reports why an attempt produced no version and shows the matching note.
    ///
    /// The line carries the cause, the stop reason, the length and the cap. It
    /// never carries the transcript or the rewrite: the log is a file on disk
    /// that outlives the take.
    private func fail(
        note: String,
        reason: String,
        stop: ChatStopReason?,
        style: RewriteStyle,
        characters: Int,
        limit: Int,
        offersRetry: Bool
    ) {
        Log.shared.warn("rewrite.attempt.failed", [
            "reason": .string(reason),
            "stop": .string(Self.stopName(stop)),
            "characters": .int(characters),
            "limit": .int(limit),
            "style": .string(style.id),
            "model": .string(factory.model()),
        ])
        fail(note: note, retryStyleID: offersRetry ? style.id : nil)
    }

    /// The log's name for a stop reason, so a missing one is not a blank field.
    private static func stopName(_ stop: ChatStopReason?) -> String {
        guard let stop else { return "none" }
        switch stop {
        case .endTurn: return "endTurn"
        case .toolCalls: return "toolCalls"
        case .length: return "length"
        case .contentFilter: return "contentFilter"
        case .other(let value): return "other(\(value))"
        }
    }

    /// The sentence the card shows when a style a saved version names is gone.
    static let unavailableStyleNote = "That style is no longer available."
    /// The sentence the card shows when the style still exists but cannot run.
    static let unavailableNowNote = "Rewriting isn't available right now."

    /// Reports a failed attempt and shows its note.
    ///
    /// - Parameters:
    ///   - note: the sentence the card shows.
    ///   - kind: how the note is drawn.
    ///   - retryStyleID: the style a retry would run, when one could succeed.
    ///   - duration: how long the note stays, in seconds, or `nil` for
    ///     ``Timing/failureNote``. A note that names the reason for the failure
    ///     is given ``Timing/reasonNote`` instead.
    private func fail(
        note: String,
        kind: RewriteCard.NoteKind = .failure,
        retryStyleID: String? = nil,
        duration: TimeInterval? = nil
    ) {
        cancelWork()
        card?.phase = .offered
        card?.draft = ""
        showNote(note, kind: kind, retryStyleID: retryStyleID, duration: duration)
    }

    /// Shows one line under the body and takes it away again.
    ///
    /// It changes no phase and discards no version: it is the answer to an act
    /// that could not be carried out, not a report that an attempt failed.
    ///
    /// - Parameters:
    ///   - note: the sentence the card shows.
    ///   - kind: how the note is drawn.
    ///   - retryStyleID: the style a retry would run, when one could succeed.
    ///   - duration: how long the note stays, in seconds, or `nil` for
    ///     ``Timing/failureNote``.
    private func showNote(
        _ note: String,
        kind: RewriteCard.NoteKind = .failure,
        retryStyleID: String? = nil,
        duration: TimeInterval? = nil
    ) {
        card?.showNote(note, kind: kind, retryStyleID: retryStyleID)
        startNoteCountdown(.seconds(duration ?? timing.failureNote))
    }

    /// Takes the note under the body away, with the countdown that would have
    /// taken it away itself.
    private func clearNote() {
        cancelNoteCountdown()
        card?.clearNote()
    }

    /// Starts the countdown that clears the note, or restarts it with the time
    /// it is given.
    ///
    /// The deadline is kept on the monotonic clock, so the time left when a
    /// pointer holds the note is a reading of the countdown rather than of the
    /// wall clock. A restart replaces the countdown: the newest note is the one
    /// the card is explaining.
    ///
    /// - Parameter duration: how long the note stays, in seconds.
    private func startNoteCountdown(_ duration: Duration) {
        noteTask?.cancel()
        noteGeneration += 1
        let deadline = ContinuousClock.now.advanced(by: duration)
        noteCountdown = NoteCountdown(deadline: deadline)
        let token = noteGeneration
        let takeToken = take
        noteTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled,
                  let self,
                  self.noteGeneration == token,
                  self.take == takeToken
            else { return }
            self.noteCountdown = nil
            self.noteTask = nil
            self.card?.clearNote()
        }
    }

    /// Stops the note's countdown without touching the note.
    private func cancelNoteCountdown() {
        noteGeneration += 1
        noteTask?.cancel()
        noteTask = nil
        noteCountdown = nil
    }

    /// Holds the note's countdown while the pointer is inside its strip.
    ///
    /// The strip is the only place a failure is explained, so pointing at it is
    /// reading it: the countdown stops for as long as the pointer stays, and
    /// leaving resumes the time that was left rather than the whole of it.
    ///
    /// - Parameter inside: whether the pointer is inside the strip.
    func noteHover(_ inside: Bool) {
        guard var countdown = noteCountdown else { return }
        if inside {
            guard countdown.held == nil else { return }
            noteTask?.cancel()
            noteTask = nil
            countdown.held = ContinuousClock.now.duration(to: countdown.deadline)
            noteCountdown = countdown
        } else {
            guard let remaining = countdown.held else { return }
            startNoteCountdown(max(.zero, remaining))
        }
    }

    /// Clears the note under the body now, ending its countdown.
    func dismissNote() {
        guard card?.note != nil else { return }
        clearNote()
    }

    /// Stops the attempt that is running and invalidates its events. The note
    /// under the body has its own countdown, so stopping a request must not
    /// cancel it; the paths that clear or replace the note cancel the countdown
    /// themselves.
    private func cancelWork() {
        generation += 1
        attempt?.cancel()
        watchdog?.cancel()
        attempt = nil
        watchdog = nil
        sawActivity = false
        streamedCharacters = 0
    }

    // MARK: - The write

    /// Puts the version on the clipboard and says why on the card and in the
    /// log. The words themselves are never logged.
    private func fallBackToClipboard(
        _ text: String,
        version: RewriteVersion,
        note: String,
        reason: String
    ) {
        copyToClipboard(text)
        showClipboardFallback(version: version, note: note, reason: reason)
    }

    /// Marks the card as fallen back and logs why, for a version that is
    /// already on the clipboard.
    private func showClipboardFallback(version: RewriteVersion, note: String, reason: String) {
        // The note this one replaces is gone with its countdown: a countdown
        // still running would take this note away early.
        cancelNoteCountdown()
        card?.phase = .copied(versionID: version.id)
        card?.showNote(note)
        logFallback(version: version, reason: reason)
    }

    /// Logs a clipboard fallback. `cardChanged` marks a fallback that was not
    /// shown on the card because the card had moved on to another take or
    /// version. The words are never logged.
    private func logFallback(
        version: RewriteVersion,
        reason: String,
        cardChanged: Bool = false
    ) {
        var fields: [String: LogValue] = [
            "version": .int(version.id),
            "reason": .string(reason),
        ]
        if cardChanged { fields["card_changed"] = .bool(true) }
        Log.shared.info("rewrite.paste.fallback", fields)
    }

    /// Replaces the anchored range, following the decision table.
    private func replace(anchor: InsertionAnchor, with text: String) -> ReplacementOutcome {
        let field = anchor.field
        let range = NSRange(location: anchor.record.location, length: anchor.record.length)
        let focused = textFields.isFocused(field)
        let live = focused ? textFields.text(in: range, of: field) : nil
        let outcome = ReplacementDecision.decide(
            anchor: anchor.record,
            now: now(),
            processIdentifier: frontmost(),
            focusedIsAnchor: focused,
            textInRange: live
        )
        guard outcome == .replace else { return outcome }
        let newRange = NSRange(location: anchor.record.location, length: text.utf16.count)
        guard write(text, selecting: range, reading: newRange, in: field) else {
            return retryWrite(text, selecting: range, reading: newRange, in: field)
                ? .replace
                : .clipboardOnly(.readBackFailed)
        }
        self.anchor = InsertionAnchor(
            record: anchor.record.replacing(length: text.utf16.count, text: text, at: now()),
            field: field
        )
        return .replace
    }

    /// Retries a write once, only while the anchored range still verifies.
    ///
    /// The anchor verifies in one of two ways: the range still holds the words
    /// that were inserted, so the first write never took, or it already holds
    /// the rewrite, so the text is in place and only its read-back failed. Both
    /// are safe to write again; anything else is somebody else's sentence and
    /// the version goes to the clipboard.
    private func retryWrite(
        _ text: String,
        selecting range: NSRange,
        reading newRange: NSRange,
        in field: FocusedTextField
    ) -> Bool {
        guard textFields.isFocused(field) else { return false }
        if ReplacementDecision.matches(
            inserted: text,
            live: textFields.text(in: newRange, of: field)
        ) {
            return write(text, selecting: newRange, reading: newRange, in: field)
        }
        if let anchor, ReplacementDecision.matches(
            inserted: anchor.record.insertedText,
            live: textFields.text(in: range, of: field)
        ) {
            return write(text, selecting: range, reading: newRange, in: field)
        }
        return false
    }

    /// Selects the old range, writes over it and reads the new one back.
    private func write(
        _ text: String,
        selecting range: NSRange,
        reading newRange: NSRange,
        in field: FocusedTextField
    ) -> Bool {
        guard textFields.select(range, in: field) else { return false }
        guard textFields.setText(text, in: field) else { return false }
        guard let readBack = textFields.text(in: newRange, of: field) else { return false }
        return readBack == text
    }
}
