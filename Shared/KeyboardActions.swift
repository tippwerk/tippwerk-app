import Foundation

/// Keyboard actions (action bar, action key, "all actions" grid): id, German title, SF Symbol.
/// The keyboard's `SuggestionStripView.Action` uses the same ids.
enum KeyboardActionInfo {
    static let all: [(id: String, title: String, symbol: String)] = [
        ("textEdit", String(localized: "Text editing"), "character.cursor.ibeam"),
        ("undo", String(localized: "Undo"), "arrow.uturn.backward"),
        ("redo", String(localized: "Redo"), "arrow.uturn.forward"),
        ("oneHanded", String(localized: "One-handed mode"), "hand.raised"),
        ("keyboardMode", String(localized: "Keyboard Modes"), "keyboard.badge.ellipsis"),
        ("resize", String(localized: "Resize Keyboard"), "arrow.up.left.and.down.right.and.arrow.up.right.and.down.left"),
        ("language", String(localized: "Switch language"), "globe"),
        ("emoji", String(localized: "Emoji"), "face.smiling"),
        ("voice", String(localized: "Voice input"), "mic"),
        ("dismiss", String(localized: "Dismiss keyboard"), "keyboard.chevron.compact.down"),
        ("wordStyles", String(localized: "Word styles"), "textformat"),
        ("themeSwitch", String(localized: "Switch theme"), "paintpalette"),
        ("settings", String(localized: "Settings"), "gearshape"),
        ("arrowLeft", String(localized: "Arrow Left"), "arrow.left"),
        ("arrowRight", String(localized: "Arrow Right"), "arrow.right"),
        ("arrowUp", String(localized: "Arrow Up"), "arrow.up"),
        ("arrowDown", String(localized: "Arrow Down"), "arrow.down"),
        ("allActions", String(localized: "All Actions"), "square.grid.2x2"),
    ]
    /// Quick actions on long-press only (not in the action bar).
    static let quickOnly: [(id: String, title: String, symbol: String)] = [
        ("cut", String(localized: "Cut"), "scissors"),
        ("copy", String(localized: "Copy"), "doc.on.doc"),
        ("paste", String(localized: "Paste"), "doc.on.clipboard"),
    ]

    /// Default pinned actions in the action bar (language, emoji and voice are intentionally omitted
    /// by default since language lives on space/globe, emoji on its dedicated key, and voice on emoji long-press).
    static let defaultBar = ["textEdit", "undo", "redo", "dismiss", "allActions"]
    static let maxBar = 10
    /// The configured action bar (App Group "actionBar"), unknown ids dropped.
    static var bar: [String] {
        let ids = KeyboardSettings.defaults.stringArray(forKey: KeyboardSettings.Key.actionBar.rawValue) ?? defaultBar
        return ids.filter { id in all.contains { $0.id == id } }
    }

    static func title(_ id: String) -> String { (all + quickOnly).first { $0.id == id }?.title ?? id }
    static func symbol(_ id: String) -> String { (all + quickOnly).first { $0.id == id }?.symbol ?? "questionmark" }
}
