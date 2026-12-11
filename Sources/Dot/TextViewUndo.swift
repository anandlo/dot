import AppKit

extension NSTextView {
    /// Drops the typing Command-Z could undo in this view.
    ///
    /// Undo replays each edit at the range it was typed at. Once the text has
    /// been replaced from outside, those ranges point into other words, and an
    /// undo would cut the new text apart. The text system registers typing
    /// against the text storage rather than the view, so that is the target.
    func clearUndoHistory() {
        guard let textStorage else { return }
        undoManager?.removeAllActions(withTarget: textStorage)
    }
}
