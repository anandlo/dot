import AppKit
import DotCore
import SwiftUI

/// Owns the settings window.
///
/// The host is created once, out of sight while Dot is idle after launch or
/// when settings are first asked for, and reused after that; it owns the
/// window and rebuilds it after a close. Dot is an accessory app, so opening
/// the window is the one moment it deliberately comes forward, and only
/// because the user picked Settings. The window itself is the shared
/// `DotWindowHost`: transparent title bar, native traffic lights and the warm
/// paper surface.
@MainActor
final class SettingsWindowController {
    private var host: DotWindowHost?
    private var onClose: (() -> Void)?
    private var pageRequest: SettingsPageRequest?
    private var keyField: KeyField?
    private let offscreen: Bool
    private let headless: Bool

    init(offscreen: Bool = false, headless: Bool? = nil) {
        self.offscreen = offscreen
        self.headless = headless ?? offscreen
    }

    var isVisible: Bool {
        host?.window?.isVisible ?? false
    }

    /// The pages built ahead of a first visit. About is not among them: its
    /// entrance plays when the page is built.
    private static let pagesBuiltAhead: [SettingsView.Page] = [
        .general, .provider, .shortcuts, .appearance, .assistant,
    ]

    /// The next page to build before anyone visits it, once the window exists.
    private var nextPageAhead: SettingsView.Page? {
        Self.pagesBuiltAhead.first { pageRequest?.pagesBuiltAhead.contains($0) != true }
    }

    /// Whether building ahead still has something to do.
    var canBuildAhead: Bool { host?.hasContent != true || nextPageAhead != nil }

    var isBuilt: Bool { host?.hasContent == true }

    /// Builds one more page behind the current one.
    func buildNextPage() {
        guard isBuilt, let page = nextPageAhead else { return }
        pageRequest?.pagesBuiltAhead.insert(page)
        layOut()
    }

    private func layOut() {
        host?.window?.contentView?.layoutSubtreeIfNeeded()
        host?.window?.displayIfNeeded()
    }

    /// Shows the settings, or with `reveal` off builds the window for a later
    /// show and leaves it out of sight.
    func show(
        store: ConfigStore,
        providers: [MenuProvider],
        tab: Int = 0,
        onChange: @escaping () -> Void,
        onSetAPIKey: @escaping (String, String, [URL]?) async -> String?,
        onDeleteAPIKey: @escaping (String) async -> String? = { _ in nil },
        onDeleteAllAPIKeys: @escaping () async -> String? = { nil },
        onChangeShortcut: @escaping () -> Void,
        onChangePasteShortcut: @escaping () -> Void = {},
        onChangePaletteShortcut: @escaping () -> Void = {},
        onOpenWelcome: @escaping () -> Void = {},
        onClose: @escaping () -> Void = {},
        credentialAccess: CredentialAccessControl? = nil,
        credentialEndpoint: CredentialEndpointControl? = nil,
        credentialBundle: CredentialBundleStore = .shared,
        selectionBinding: SettingsReplaySelection? = nil,
        keyField suppliedKeyField: KeyField? = nil,
        reveal: Bool = true
    ) {
        guard reveal || !isBuilt else { return }
        self.onClose = onClose
        if keyField == nil { keyField = suppliedKeyField ?? KeyField() }
        let request = existingPageRequest(providers: providers)
        request.tab = tab
        request.providers = providers
        if reveal {
            request.microphoneDevices = headless ? [] : MicrophoneCatalog.devices()
            request.defaultInputUID = headless ? nil : MicrophoneCatalog.recordingDeviceUID(configured: nil)
            request.revision += 1
        }
        let host = existingHost()
        let field = keyField!
        if host.isRetained && host.hasContent {
            host.reveal()
        } else {
            host.replaceContent {
                SettingsView(
                    store: store,
                    providers: providers,
                    tab: tab,
                    onChange: onChange,
                    onSetAPIKey: onSetAPIKey,
                    onDeleteAPIKey: onDeleteAPIKey,
                    onDeleteAllAPIKeys: onDeleteAllAPIKeys,
                    onChangeShortcut: onChangeShortcut,
                    onChangePasteShortcut: onChangePasteShortcut,
                    onChangePaletteShortcut: onChangePaletteShortcut,
                    onOpenWelcome: onOpenWelcome,
                    keyField: field,
                    credentialEndpoint: credentialEndpoint,
                    credentialBundle: credentialBundle
                )
                .environment(\.settingsHeadless, headless)
                .environment(\.credentialAccess, credentialAccess)
                .environment(\.credentialEndpoint, credentialEndpoint)
                .environment(\.settingsPageRequest, request)
                #if DEBUG
                .environment(\.settingsReplaySelection, selectionBinding)
                .environment(\.assistantStyleSelectionPreview, selectionBinding?.assistantStyleSelection)
                #endif
            }
            if reveal { host.reveal() } else { layOut() }
        }
    }

    /// Closes the window without the usual fade.
    ///
    /// This is the path used when Dot is terminating: the process is about to
    /// disappear, so an animation would only delay it.
    func close() {
        host?.dismiss(animated: false)
    }

    private func existingPageRequest(providers: [MenuProvider]) -> SettingsPageRequest {
        if let pageRequest { return pageRequest }
        let request = SettingsPageRequest(tab: 0, providers: providers)
        pageRequest = request
        return request
    }

    private func existingHost() -> DotWindowHost {
        if let host {
            return host
        }
        let host = DotWindowHost(
            title: "Dot Settings",
            size: CGSize(width: 820, height: 600),
            offscreen: offscreen,
            retainOnClose: true,
            onClose: { [weak self] in
                self?.onClose?()
            }
        )
        self.host = host
        return host
    }
}
