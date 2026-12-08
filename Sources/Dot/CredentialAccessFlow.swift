import AppKit
import DotCore
import SwiftUI

/// The one alert the first keyed action shows.
@MainActor
protocol CredentialAccessPresenting: AnyObject {
    func present() -> Bool
}

/// The gate as a view can ask it, without touching a Keychain or an alert.
@MainActor
struct CredentialAccessControl {
    var decision: @MainActor (String) -> CredentialAccessDecision
    /// Explains the prompt before a user action reads a saved key.
    ///
    /// Returns whether the explanation took the action. When it did, the
    /// completion is called once with whether the action may go on. When it
    /// did not, because no explanation is owed, the completion is never called
    /// and the caller goes on at once.
    var request: @MainActor (String, @escaping @MainActor (Bool) -> Void) -> Bool
}

private struct CredentialAccessControlKey: EnvironmentKey {
    static let defaultValue: CredentialAccessControl? = nil
}

extension EnvironmentValues {
    var credentialAccess: CredentialAccessControl? {
        get { self[CredentialAccessControlKey.self] }
        set { self[CredentialAccessControlKey.self] = newValue }
    }
}

/// Builds the one alert, with the app icon NSAlert supplies by default.
@MainActor
enum CredentialAccessAlertFactory {
    static func make() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = CredentialAccessNotice.messageText
        alert.informativeText = CredentialAccessNotice.informativeText
        alert.addButton(withTitle: CredentialAccessNotice.continueTitle)
        alert.addButton(withTitle: CredentialAccessNotice.deferTitle)
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = "\u{1b}"
        return alert
    }
}

/// The native, app-modal explanation.
@MainActor
final class NativeCredentialAccessPresenter: CredentialAccessPresenting {
    func present() -> Bool {
        let alert = CredentialAccessAlertFactory.make()
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Remembers the application Dot interrupted and brings it back when the flow ends.
struct CredentialAccessFocus: Sendable {
    var remember: @MainActor () -> Void
    var activate: @MainActor () -> Void
    var restore: @MainActor () -> Void

    static let live = CredentialAccessFocus(
        remember: { CredentialAccessFocusState.previous = NSWorkspace.shared.frontmostApplication },
        activate: { NSApp.activate(ignoringOtherApps: true) },
        restore: {
            CredentialAccessFocusState.previous?.activate()
            CredentialAccessFocusState.previous = nil
        }
    )
}

@MainActor
enum CredentialAccessFocusState {
    static var previous: NSRunningApplication?
}

/// Every touchpoint of the explained read, injected so tests never see a dialog.
@MainActor
struct CredentialAccessEnvironment {
    var gate: CredentialAccessGate
    var storedProviderIDs: @Sendable ([String]) -> Set<String>
    var runningSignature: CodeIdentity.Reader
    var marker: AccessSignatureStore
    var presenter: any CredentialAccessPresenting
    var focus: CredentialAccessFocus
    var observation: (String) -> CredentialAccessObservation?
    var credentials: CredentialCache
    var launchProbe: CredentialProbe

    static var live: CredentialAccessEnvironment {
        CredentialAccessEnvironment(
            gate: CredentialAccessGate(),
            storedProviderIDs: { CredentialStore.hasKeys(for: $0) },
            runningSignature: CodeIdentity.read,
            marker: AccessSignatureStore(),
            presenter: NativeCredentialAccessPresenter(),
            focus: .live,
            observation: { CredentialAccessJournal.shared.observation(for: $0) },
            credentials: .shared,
            launchProbe: AppDelegate.credentialLaunchProbe(store: .shared)
        )
    }
}
