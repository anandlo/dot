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
        var post: @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
        /// The key downs macOS has counted in the login session.
        var keyDowns: @Sendable () -> UInt32 = {
            CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown)
        }
        /// How long after a paste its key down is looked for in that count:
        /// well past the 319 to 370 ms an accepted ⌘V took, and short of the
        /// shortest dwell, so that the card is still up to be corrected.
        var countWindow = Duration.milliseconds(1500)
        var askForAccess: @Sendable () -> Void = { Paste.requestAccessibility() }
        var frontmost: @Sendable () -> FrontmostApp? = { Paste.frontmostApp }
        /// Rises with every write to the pasteboard, by anyone. Reading it
        /// reads none of the contents.
        var clipboardChanges: @Sendable () -> Int = { NSPasteboard.general.changeCount }
    }

    /// Starts watching one paste's key down, in a task of its own.
    typealias KeyDownWatch = @Sendable () -> Task<Bool, Never>

    /// Whether Dot may post synthetic key events.
    ///
    /// Posting a ⌘V needs the Accessibility permission.
    static var accessibilityGranted: Bool {
        AXIsProcessTrusted()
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
    /// - Returns: `false` when the Accessibility permission is missing or the
    ///   event could not be created.
    @discardableResult
    static func pasteCommandAsync(_ system: System = System()) async -> Bool {
        guard system.trusted() else { return false }
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return false }
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: vKeyCode, keyDown: false)
        else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        system.post(down)
        defer { system.post(up) }
        try? await Task.sleep(for: .milliseconds(15))
        return true
    }

    /// Reads the key-down count ahead of a ⌘V, and returns what watches for it
    /// to rise once the key has gone out.
    ///
    /// macOS can drop a posted key and say nothing, for one when the
    /// Accessibility entry is removed from under a running Dot. The watch ends
    /// when the count has risen, or after ``System/countWindow`` without, logs
    /// `paste.counted` and yields whether it rose. A ⌘V macOS accepted was
    /// counted after 319 to 370 ms (3 of 3, build 27a4e3c), and an event it
    /// refused was not counted (1 of 1, a mouse move).
    ///
    /// Known limits. A key pressed meanwhile raises the count too and can hide
    /// a refusal, the paste shortcut's own key and Return in the palette among
    /// them. Settings and the auto-paste toggle follow `AXIsProcessTrusted`
    /// alone and may not show a removal while Dot runs.
    static func keyDownWatch(_ system: System = System()) -> KeyDownWatch {
        let before = system.keyDowns()
        let started = ContinuousClock.now
        return {
            Task.detached {
                let clock = ContinuousClock()
                let deadline = started.advanced(by: system.countWindow)
                var counted = system.keyDowns() != before
                while !counted, clock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(5))
                    counted = system.keyDowns() != before
                }
                Log.shared.info("paste.counted", [
                    "counted": .bool(counted),
                    "ms": .int(Int(started.duration(to: clock.now) / .milliseconds(1))),
                ])
                return counted
            }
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
