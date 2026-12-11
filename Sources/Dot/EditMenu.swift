import AppKit

/// The main menu that gives Dot's text fields their standard editing shortcuts.
///
/// Dot is a menu bar app and never shows a menu bar, but AppKit still turns
/// Command-key shortcuts into actions through the main menu. With no Edit menu,
/// Command-V, Command-C, Command-X, Command-A and Command-Z reach nothing, so a
/// key cannot be pasted into the API key fields and no text field in Settings
/// answers those shortcuts. The menu is never drawn; its items only route each
/// shortcut to whichever field has the keyboard. A view that takes Command-key
/// shortcuts in `performKeyEquivalent(with:)`, as the shortcut recorder does,
/// still gets them first. A view that waits for one of these shortcuts in
/// `keyDown(with:)` never sees it, even when no item can act, so it answers the
/// item's action instead, as the History list answers Copy.
@MainActor
enum EditMenu {
    /// A main menu with an empty application menu and the Edit menu.
    ///
    /// Each Edit item has no target, so its action goes to the first
    /// responder: the field being edited.
    static func makeMainMenu() -> NSMenu {
        let main = NSMenu(title: "Main")
        let application = NSMenuItem(title: "Dot", action: nil, keyEquivalent: "")
        application.submenu = NSMenu(title: "Dot")
        main.addItem(application)

        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }
}
