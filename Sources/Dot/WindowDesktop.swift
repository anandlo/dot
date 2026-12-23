import AppKit
import DotCore

/// Keeps Dot's windows on the desktop the person is looking at.
///
/// macOS can leave a window on one desktop while its collection behaviour still
/// says that it joins all of them. Setting the same behaviour again does
/// nothing, and ordering the window front shows it where it was left. The
/// window server has to see the behaviour change, which takes a commit between
/// the two values.
extension NSWindow {
    /// Puts a window that joins every desktop back on all of them, if it is not
    /// on the current one.
    func rejoinDesktops(_ name: String) {
        guard !isOnActiveSpace, collectionBehavior.contains(.canJoinAllSpaces) else { return }
        let behavior = collectionBehavior
        collectionBehavior = behavior.subtracting(.canJoinAllSpaces)
        CATransaction.flush()
        collectionBehavior = behavior
        Log.shared.info("window.desktop.rejoined", ["window": .string(name), "visible": .bool(isVisible)])
    }

    /// Orders a hidden window front on the current desktop instead of the one
    /// it was closed on. It belongs to that one desktop afterwards.
    func bringToCurrentDesktop(_ orderFront: () -> Void) {
        guard !isVisible, !isOnActiveSpace else { return orderFront() }
        let behavior = collectionBehavior
        collectionBehavior = behavior.union(.moveToActiveSpace)
        CATransaction.flush()
        orderFront()
        CATransaction.flush()
        collectionBehavior = behavior
    }
}
