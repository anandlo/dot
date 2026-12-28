import DotCore

/// The grammar chosen for one delivery, and the plan that carries it.
struct PerAppFormatDelivery {
    let grammar: OutputGrammar.Result?
    let plan: TranscriptDelivery
}

/// Composes the per-app grammar and the delivery plan from the same inputs the
/// delivery path has: the config in force, the app frontmost at the press, and
/// the transcript the provider returned.
func perAppFormatDelivery(
    for transcript: String,
    config: DotConfig,
    frontmostBundleIdentifier: String?
) -> PerAppFormatDelivery {
    let grammar: OutputGrammar.Result?
    if config.outputGrammarEnabled {
        let target = config.dictationTarget(for: frontmostBundleIdentifier)
        grammar = target == .plain ? nil : OutputGrammar.result(for: transcript, target: target)
    } else {
        grammar = nil
    }
    return PerAppFormatDelivery(
        grammar: grammar,
        plan: TranscriptDelivery.plan(transcript: transcript, grammar: grammar)
    )
}

/// The result of one delivery, including what the guard decided.
struct DispatchedTranscript {
    let grammar: OutputGrammar.Result?
    let plan: TranscriptDelivery
    let decision: PasteDecision
    let delivery: HUDDelivery
    let anchor: InsertionAnchor?
}

/// Runs a finished transcript through the paste guard and the final paste,
/// without blocking the main thread on the focus capture or the keystroke.
///
/// The original words go on the clipboard before the guard, the insertion goes
/// on it only when a paste is allowed, and the original words are restored
/// after a successful paste of a rewritten transcript. Something the person
/// copies while the delivery waits stays on the clipboard unless a paste goes
/// out. A key macOS did not take ends as a copy, with its own reason.
@MainActor
func dispatchTranscriptAsync(
    transcript: String,
    config: DotConfig,
    atPress: FrontmostApp?,
    atDelivery: () -> FrontmostApp?,
    accessibilityGranted: () async -> Bool,
    ownBundleIdentifier: String,
    shouldCaptureAnchor: () -> Bool,
    captureAnchor: (String) async -> InsertionAnchor?,
    copy: (String) -> Void,
    clipboardUnchanged: () -> Bool,
    pasteCommand: () async -> Paste.Outcome,
    restore: (String, String) -> Void
) async -> DispatchedTranscript {
    let formatted = perAppFormatDelivery(
        for: transcript,
        config: config,
        frontmostBundleIdentifier: atPress?.bundleIdentifier
    )
    let plan = formatted.plan
    copy(plan.clipboard)
    let capture = shouldCaptureAnchor()
    // Asked first, so that the frontmost app below is the one that is there
    // after the wait. With auto-paste off the answer decides nothing.
    let granted = config.autoPaste ? await accessibilityGranted() : false
    let decision = PasteDecision.decide(
        atPress: atPress,
        atDelivery: atDelivery(),
        accessibilityGranted: granted,
        autoPasteEnabled: config.autoPaste,
        ownBundleIdentifier: ownBundleIdentifier
    )

    switch decision {
    case .paste:
        let rewritten = plan.insertion != plan.clipboard
        // Something the person has copied since is left alone until a key is
        // sure to go out.
        if rewritten, clipboardUnchanged() {
            copy(plan.insertion)
        }
        let anchor = capture ? await captureAnchor(plan.insertion) : nil
        guard !Task.isCancelled else {
            if rewritten, clipboardUnchanged() {
                copy(plan.clipboard)
            }
            return DispatchedTranscript(
                grammar: formatted.grammar,
                plan: plan,
                decision: decision,
                delivery: .copied,
                anchor: nil
            )
        }
        // Something copied during the waits above would be pasted instead.
        if !clipboardUnchanged() {
            copy(plan.insertion)
        }
        let outcome = await pasteCommand()
        guard outcome == .sent else {
            // A refused key is known up to a second after it went out, time
            // enough to copy something else.
            if clipboardUnchanged() {
                copy(plan.clipboard)
            }
            return DispatchedTranscript(
                grammar: formatted.grammar,
                plan: plan,
                decision: outcome == .refused ? .copy(.postRefused) : decision,
                delivery: .copied,
                anchor: nil
            )
        }
        if rewritten {
            restore(plan.clipboard, plan.insertion)
        }
        return DispatchedTranscript(
            grammar: formatted.grammar,
            plan: plan,
            decision: decision,
            delivery: .pasted,
            anchor: anchor
        )
    case .copy:
        return DispatchedTranscript(
            grammar: formatted.grammar,
            plan: plan,
            decision: decision,
            delivery: .copied,
            anchor: nil
        )
    }
}
