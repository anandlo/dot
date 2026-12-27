import AppKit
import ApplicationServices
import Foundation
import DotCore

/// Delivers text to wherever the user is working.
enum Paste {
    /// The virtual key code of `V`.
    private static let vKeyCode: CGKeyCode = 9

    /// What a paste asks of macOS, replaceable so a test can answer for it.
    struct System: Sendable {
        var trusted: @Sendable () -> Bool = { AXIsProcessTrusted() }
        var mayPost: @Sendable () -> Bool = { CGPreflightPostEventAccess() }
        /// The key downs macOS has counted in the login session.
        var keyDowns: @Sendable () -> UInt32 = {
            CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
        }
        var post: @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
        var askForAccess: @Sendable () -> Void = { Paste.requestAccessibility() }
        var frontmost: @Sendable () -> FrontmostApp? = { Paste.frontmostApp }

        /// Whether Dot may post synthetic key events.
        ///
        /// Both answers have to agree. Neither is documented to follow a
        /// permission withdrawn while Dot runs, so a paste also checks that
        /// its key down was counted.
        var granted: Bool { trusted() && mayPost() }

        /// Both permission answers, for the log of a paste that did not go out.
        var permissionFields: [String: LogValue] {
            ["ax_trusted": .bool(trusted()), "post_access": .bool(mayPost())]
        }
    }

    /// What became of one ⌘V.
    enum Outcome: Equatable, Sendable {
        case sent
        /// Dot may not post, so nothing was posted.
        case notPermitted
        /// macOS did not count the key down, so it did not take it.
        case refused
        /// The events could not be made.
        case failed

        /// What the log calls the reason, or `nil` for a paste that went out.
        var failureReason: String? {
            switch self {
            case .sent: nil
            case .notPermitted: "accessibility_missing"
            case .refused: "post_refused"
            case .failed: "command_failed"
            }
        }

        /// The paste guard's reason when macOS would not let the paste through.
        var copyReason: PasteDecision.CopyReason? {
            switch self {
            case .notPermitted: .accessibilityMissing
            case .refused: .postRefused
            case .sent, .failed: nil
            }
        }
    }

    /// How long a key down may take to show in the count before the paste is
    /// called refused. Calling a paste that went out refused is the worse
    /// mistake, so this is generous.
    private static let countDeadline = Duration.seconds(1)

    /// Whether Dot may post synthetic key events.
    ///
    /// Posting a ⌘V needs the Accessibility permission.
    static var accessibilityGranted: Bool {
        System().granted
    }

    /// Asks for the Accessibility permission, showing the system prompt.
    static func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    /// The application the user is working in, with both halves of its
    /// identity: the guard that decides whether a paste is safe compares the
    /// process and the bundle of this app with the one that was frontmost when
    /// the recording started.
    static var frontmostApp: FrontmostApp? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return FrontmostApp(
            processIdentifier: app.processIdentifier,
            bundleIdentifier: app.bundleIdentifier
        )
    }

    /// Puts text back on the pasteboard, but only when Dot is still the last
    /// writer.
    ///
    /// A rewritten transcript has to sit on the pasteboard while the paste
    /// keystroke is posted, because that is how the cursor receives it. The
    /// original words go back immediately afterwards — unless the person has
    /// copied something else in the meantime, in which case their copy wins.
    /// - Parameters:
    ///   - text: the text to put back.
    ///   - holding: the text Dot wrote, which has to still be there.
    ///   - pasteboard: the pasteboard to write to.
    static func restore(
        _ text: String,
        ifStill holding: String,
        on pasteboard: NSPasteboard = .general
    ) {
        guard pasteboard.string(forType: .string) == holding else { return }
        copy(text, to: pasteboard)
    }

    /// The pasteboard types that tell a clipboard manager to skip an entry.
    ///
    /// The convention is `nspasteboard.org`: a writer that puts something
    /// private on the pasteboard adds these types to the item, and a clipboard
    /// manager that honours the convention keeps it out of its history and off
    /// its list. A dictation is exactly that kind of item. Without the marking
    /// every clipboard manager on the Mac keeps a permanent, browsable copy of
    /// everything the person said.
    static let privateTypes: [NSPasteboard.PasteboardType] = [
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
    ]

    /// Puts text on the general pasteboard.
    static func copy(_ text: String) {
        copy(text, to: .general)
    }

    /// Puts text on a pasteboard, marked as private.
    ///
    /// - Parameters:
    ///   - text: the text to write.
    ///   - pasteboard: the pasteboard to write it to.
    static func copy(_ text: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.declareTypes([.string] + privateTypes, owner: nil)
        pasteboard.setString(text, forType: .string)
    }

    /// Sends a ⌘V to the frontmost application without blocking the calling thread,
    /// guaranteeing key-up even if the task is cancelled during the key hold.
    ///
    /// macOS drops a key event it does not allow without telling the sender, so
    /// the key down counter is read before the post and after it. A key the
    /// person presses meanwhile can hide a refusal and cannot invent one.
    ///
    /// - Returns: what became of the key press.
    @discardableResult
    static func pasteCommandAsync(_ system: System = System()) async -> Outcome {
        guard system.granted else { return .notPermitted }
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return .failed }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        else { return .failed }
        down.flags = .maskCommand
        up.flags = .maskCommand
        let before = system.keyDowns()
        system.post(down)
        try? await Task.sleep(for: .milliseconds(15))
        system.post(up)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: countDeadline)
        while system.keyDowns() == before {
            // A cancelled task cannot wait, so it cannot tell a refusal.
            if Task.isCancelled { break }
            if clock.now >= deadline { return .refused }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return .sent
    }
}

/// The system places Dot sends the user to.
enum SystemAction {
    /// Opens System Settings on the Microphone privacy page.
    static func openMicrophoneSettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
    }

    /// Opens System Settings on the Accessibility privacy page.
    static func openAccessibilitySettings() {
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    /// Reveals the log file in Finder.
    static func revealLog() {
        let url = Log.defaultURL()
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url.deletingLastPathComponent())
        }
    }

    private static func open(_ string: String) {
        guard let url = URL(string: string) else { return }
        NSWorkspace.shared.open(url)
    }
}
