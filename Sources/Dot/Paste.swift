import AppKit
import ApplicationServices
import Foundation
import IOKit.hid
import DotCore

/// Delivers text to wherever the user is working.
enum Paste {
    /// The virtual key code of `V`.
    private static let vKeyCode: CGKeyCode = 9

    /// What macOS answered when asked whether Dot may post key events.
    ///
    /// Without the first answer nothing is posted. Either one can be stale in a
    /// running app: `trusted` can stay yes after the Accessibility entry is
    /// removed, and `postAccess` stays no after it is granted. Where only
    /// `trusted` says yes, the key is posted and macOS's count of it decides.
    struct Access: Equatable, Sendable {
        var trusted: Bool
        var postAccess: Bool

        /// Both answers, for the log of a paste that did not go out.
        var logFields: [String: LogValue] {
            ["ax_trusted": .bool(trusted), "post_access": .bool(postAccess)]
        }
    }

    /// What a paste asks of macOS, replaceable so a test can answer for it.
    struct System: Sendable {
        var trusted: @Sendable () -> Bool = { AXIsProcessTrusted() }
        var postAccess: @Sendable () -> IOHIDAccessType = {
            IOHIDCheckAccess(kIOHIDRequestTypePostEvent)
        }
        /// The key downs macOS has counted in the login session.
        var keyDowns: @Sendable () -> UInt32 = {
            CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
        }
        /// How long after a paste its key down is looked for in that count.
        var countWindow = Duration.seconds(1)
        var post: @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
        var askForAccess: @Sendable () -> Void = { Paste.requestAccessibility() }
        var frontmost: @Sendable () -> FrontmostApp? = { Paste.frontmostApp }
        /// Rises with every write to the pasteboard, by anyone. Reading it
        /// reads none of the contents.
        var clipboardChanges: @Sendable () -> Int = { NSPasteboard.general.changeCount }

        /// Both answers, read off the main thread: the second is a blocking
        /// call to `tccd` that takes tens of milliseconds.
        func access() async -> Access {
            Access(trusted: trusted(), postAccess: postAccess() == kIOHIDAccessTypeGranted)
        }
    }

    /// What became of one ⌘V.
    enum Outcome: Equatable, Sendable {
        case sent
        /// Dot may not post, so nothing was posted.
        case notPermitted
        /// The key went out, the two answers disagreed and macOS did not count it.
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
    }

    /// Whether Settings, the auto-paste toggle and the launch line call the
    /// Accessibility permission granted.
    ///
    /// The first answer alone, which follows a grant at once. It can still say
    /// yes after the entry is removed from under a running Dot, which only a
    /// paste finds out.
    static var accessibilityGranted: Bool {
        AXIsProcessTrusted()
    }

    /// Records that a key went out and its outcome was not shown, because the
    /// app is quitting.
    static func logUnreportedForQuit() {
        Log.shared.info("paste.unreported", ["reason": .string("quitting")])
    }

    /// Records that a paste stopped because the app is quitting.
    static func logAbandonedForQuit() {
        Log.shared.info("paste.abandoned", ["reason": .string("quitting")])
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
    /// The key is not held back for the count. Where the two answers disagree
    /// only the outcome is: it is returned once the key has been counted, or
    /// after ``System/countWindow`` without. Nothing is remembered from one
    /// paste to the next, because an entry removed after a grant leaves both
    /// answers as the grant did, and only its own count tells it apart.
    ///
    /// - Parameter access: what macOS answered for this paste. The caller asks
    ///   first, so that its own checks on the frontmost app come after the wait.
    /// - Returns: what became of the key press.
    @discardableResult
    static func pasteCommandAsync(_ system: System = System(), access: Access) async -> Outcome {
        guard access.trusted else { return .notPermitted }
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return .failed }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        else { return .failed }
        down.flags = .maskCommand
        up.flags = .maskCommand
        let before = system.keyDowns()
        let posted = ContinuousClock.now
        system.post(down)
        let count = countKeyDown(after: before, since: posted, system)
        try? await Task.sleep(for: .milliseconds(15))
        system.post(up)
        guard !access.postAccess else { return .sent }
        return await count.value ? .sent : .refused
    }

    /// Watches for the key-down count to rise after a paste, and logs whether it
    /// did and when it was seen to.
    ///
    /// A ⌘V macOS accepted was counted after 319 to 370 ms (3 of 3, build
    /// 27a4e3c), and an event it refused was not counted (1 of 1, a mouse move).
    /// A key the person presses meanwhile raises the count too, so a refused
    /// paste can then read as sent. A task of its own, so that cancelling the
    /// paste does not cut the wait short.
    private static func countKeyDown(
        after before: UInt32,
        since posted: ContinuousClock.Instant,
        _ system: System
    ) -> Task<Bool, Never> {
        Task.detached {
            let clock = ContinuousClock()
            let deadline = posted.advanced(by: system.countWindow)
            var counted = system.keyDowns() != before
            while !counted, clock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
                counted = system.keyDowns() != before
            }
            Log.shared.info("paste.counted", [
                "counted": .bool(counted),
                "ms": .int(Int(posted.duration(to: clock.now) / .milliseconds(1))),
            ])
            return counted
        }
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
