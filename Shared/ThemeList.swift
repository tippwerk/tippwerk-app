import Foundation

/// Theme presets (ids stored in the App Group) with German names and preview colours
/// (key, special key, accent; dark variant), shared by the app and the keyboard.
enum ThemeInfo {
    /// The theme when none was picked (new installs).
    static let defaultId = "tippwerk"

    static let all: [(id: String, title: String, preview: [UInt32])] = [
        // proper names, the same in every language
        ("tippwerk", "Tippwerk", [0x2C3035, 0x1F2226, 0xFF6A2B]),
        ("system", String(localized: "System (like iOS)"), [0x454545, 0x333333, 0x739EFF]),
        ("wortlaut", "Wortlaut", [0x232C29, 0x18201E, 0x4FD1A5]),
        ("amoled", String(localized: "Black (in dark mode)"), [0x101010, 0x000000, 0x7FA8FF]),
        ("purple", String(localized: "Purple"), [0x3A2D52, 0x2B2140, 0xC9A6FF]),
        ("green", String(localized: "Green"), [0x26392D, 0x1C2C22, 0x8FE0A8]),
        ("catppuccin", String(localized: "Catppuccin"), [0x313244, 0x1E1E2E, 0xF4B8E4]),
    ]

    /// Presets followed by the custom themes (preview from their dark variant).
    static var available: [(id: String, title: String, preview: [UInt32])] {
        all + CustomThemeStore.all.map { ($0.id, $0.name, [$0.dark.key, $0.dark.specialKey, $0.dark.accent]) }
    }

    static func title(_ id: String) -> String { available.first { $0.id == id }?.title ?? id }
}
