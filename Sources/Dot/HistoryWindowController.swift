import AppKit
import DotCore
import SwiftUI

/// Owns the History window.
///
/// The host is created the first time the window is asked for and reused after
/// that. `show` replaces the content, so calling it again with a fresh history
/// keeps an already-open window current after a copy or a clear, and `refresh`
/// redraws an open window without bringing it forward. The controller never
/// reads the history file: the caller passes the transcripts and owns the copy
/// and clear behaviour.
@MainActor
final class HistoryWindowController {
    private var host: DotWindowHost?
    private let offscreen: Bool
    #if DEBUG
    /// The history the window last drew, for a test.
    private(set) var debugShownHistory: [String] = []
    #endif

    init(offscreen: Bool = false) {
        self.offscreen = offscreen
    }

    /// Whether the window is on screen.
    var isVisible: Bool {
        host?.window?.isVisible ?? false
    }

    /// Shows the history, creating the window the first time.
    func show(
        history: [String],
        recordHotkey: Hotkey,
        onCopy: @escaping (String) -> Void,
        onClear: @escaping () -> Void
    ) {
        #if DEBUG
        debugShownHistory = history
        #endif
        let host = existingHost()
        host.present {
            historyView(
                history: history,
                recordHotkey: recordHotkey,
                onCopy: onCopy,
                onClear: onClear
            )
        }
    }

    /// Redraws an open window with a new history.
    ///
    /// A window that is not on screen is left alone: the next `show` builds the
    /// list then. The redraw replaces the rows in place and never brings the
    /// window forward, so whatever holds the key keeps it.
    func refresh(
        history: [String],
        recordHotkey: Hotkey,
        onCopy: @escaping (String) -> Void,
        onClear: @escaping () -> Void
    ) {
        guard isVisible else { return }
        #if DEBUG
        debugShownHistory = history
        #endif
        host?.replaceContent {
            historyView(
                history: history,
                recordHotkey: recordHotkey,
                onCopy: onCopy,
                onClear: onClear
            )
        }
    }

    /// Closes the window with the same short fade as every light window.
    func close() {
        host?.dismiss()
    }

    private func historyView(
        history: [String],
        recordHotkey: Hotkey,
        onCopy: @escaping (String) -> Void,
        onClear: @escaping () -> Void
    ) -> HistoryView {
        HistoryView(
            history: history,
            onCopy: onCopy,
            onClear: onClear,
            onClose: { [weak self] in
                self?.close()
            },
            recordHotkey: recordHotkey
        )
    }

    private func existingHost() -> DotWindowHost {
        if let host {
            return host
        }
        let host = DotWindowHost(
            title: "History",
            size: CGSize(width: 620, height: 560),
            offscreen: offscreen
        )
        self.host = host
        return host
    }
}
