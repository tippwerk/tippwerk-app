import UIKit

struct Theme: Equatable {
    var key: UIColor
    var specialKey: UIColor
    var keyPressed: UIColor
    var label: UIColor
    var secondaryLabel: UIColor
    var accent: UIColor
    var shadow: UIColor
    /// Own suggestion text colour (custom themes); nil: derived from the label.
    var suggestionColor: UIColor? = nil
    /// The default "system" look, where panels copy the iOS keyboard's own greys.
    var isSystem = false
    /// Accent on the always-visible parts too: the auto-correct suggestion and active shift.
    var accentKeys = false
    /// Suggestion strip text: the system keyboard uses a soft grey (measured 163/255 on dark).
    var suggestion: UIColor { suggestionColor ?? label.withAlphaComponent(0.6) }
    /// Text and icons drawn on `accent`: black on light accents (most dark-mode accents are pastel,
    /// where white reads at ~1.3–2.6:1), white on dark ones.
    var onAccent: UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        accent.getRed(&r, green: &g, blue: &b, alpha: &a)
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let luminance = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        // Above ~0.18 black has the higher WCAG contrast.
        return luminance > 0.179 ? .black : .white
    }

    /// Theme preset from the app ("system", "amoled", "purple", "green"). Every preset follows the
    /// system light/dark mode and keeps the keyboard backdrop transparent: iOS draws the frame around
    /// the extension (top edge, globe/mic bar) in the system appearance, so an own background or a
    /// forced style always clashes with it. Old ids ("dark", "light") fall back to "system".
    /// Custom themes (ids starting with "custom.", see `CustomTheme`) resolve the same way.
    static var preset = ThemeInfo.defaultId

    static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    private static func tinted(dark isDark: Bool, key: UInt32, special: UInt32, pressed: UInt32, accent: UInt32,
                               label: UInt32? = nil, accentKeys: Bool = false) -> Theme {
        let l = label.map(rgb) ?? (isDark ? .white : .black)
        return Theme(key: rgb(key), specialKey: rgb(special), keyPressed: rgb(pressed), label: l,
                     secondaryLabel: label.map { rgb($0).withAlphaComponent(0.7) }
                         ?? (isDark ? UIColor(white: 0.68, alpha: 1) : UIColor(white: 0.35, alpha: 1)),
                     accent: rgb(accent), shadow: UIColor(white: 0, alpha: isDark ? 0.5 : 0.3), accentKeys: accentKeys)
    }

    /// Looks transparent, but still receives touches: in a keyboard extension, taps on fully
    /// transparent areas fall through to nowhere (the gaps between suggestions were dead).
    static let touchableClear = UIColor(white: 0, alpha: 0.011)

    static func current(for traits: UITraitCollection) -> Theme {
        resolve(preset, dark: traits.userInterfaceStyle == .dark)
    }

    /// A preset or custom theme by id, in its light or dark variant.
    static func resolve(_ id: String, dark isDark: Bool) -> Theme {
        if id.hasPrefix(CustomTheme.idPrefix) {
            return CustomThemeStore.find(id)?.theme(dark: isDark) ?? systemTheme(dark: isDark)
        }
        switch (id, isDark) {
        case ("amoled", true): return tinted(dark: true, key: 0x101010, special: 0x000000, pressed: 0x2C2C2E, accent: 0x7FA8FF)
        case ("purple", true): return tinted(dark: true, key: 0x3A2D52, special: 0x2B2140, pressed: 0x54436F, accent: 0xC9A6FF)
        case ("purple", false): return tinted(dark: false, key: 0xF5F0FF, special: 0xC6B8E3, pressed: 0xDCD0F5, accent: 0x6B3FC0)
        case ("green", true): return tinted(dark: true, key: 0x26392D, special: 0x1C2C22, pressed: 0x3A5444, accent: 0x8FE0A8)
        case ("green", false): return tinted(dark: false, key: 0xF0F9F3, special: 0xB3CCBC, pressed: 0xD3E6D9, accent: 0x1E8A4A)
        // Catppuccin (MIT, Mocha / Latte).
        case ("catppuccin", true): return tinted(dark: true, key: 0x313244, special: 0x1E1E2E, pressed: 0x45475A, accent: 0xF4B8E4, label: 0xCDD6F4)
        case ("catppuccin", false): return tinted(dark: false, key: 0xEFF1F5, special: 0xCCD0DA, pressed: 0xDCE0E8, accent: 0x8839EF, label: 0x4C4F69)
        // Tippwerk signature palettes: graphite with signal orange, near-black with mint.
        case ("tippwerk", true): return tinted(dark: true, key: 0x2C3035, special: 0x1F2226, pressed: 0x41474E, accent: 0xFF6A2B, label: 0xE9ECEF, accentKeys: true)
        case ("tippwerk", false): return tinted(dark: false, key: 0xF7F8F9, special: 0xC6CBD1, pressed: 0xE1E4E8, accent: 0xE0531A, label: 0x1B1E21, accentKeys: true)
        case ("wortlaut", true): return tinted(dark: true, key: 0x232C29, special: 0x18201E, pressed: 0x35423D, accent: 0x4FD1A5, label: 0xE6F2EE, accentKeys: true)
        case ("wortlaut", false): return tinted(dark: false, key: 0xF3FAF7, special: 0xBAD2C8, pressed: 0xDAECE5, accent: 0x13805E, label: 0x0E1A16, accentKeys: true)
        default: return systemTheme(dark: isDark)
        }
    }

    private static func systemTheme(dark isDark: Bool) -> Theme {
        if isDark {
            return Theme(key: UIColor(white: 0.27, alpha: 1),
                         specialKey: UIColor(white: 0.20, alpha: 1),
                         keyPressed: UIColor(white: 0.40, alpha: 1),
                         label: .white,
                         secondaryLabel: UIColor(white: 0.65, alpha: 1),
                         accent: UIColor(red: 0.45, green: 0.62, blue: 1.0, alpha: 1),
                         shadow: UIColor(white: 0, alpha: 0.5), isSystem: true)
        }
        return Theme(key: .white,
                     specialKey: UIColor(red: 0.67, green: 0.69, blue: 0.73, alpha: 1),
                     keyPressed: UIColor(white: 0.85, alpha: 1),
                     label: .black,
                     secondaryLabel: UIColor(white: 0.35, alpha: 1),
                     accent: UIColor(red: 0.10, green: 0.35, blue: 0.85, alpha: 1),
                     shadow: UIColor(white: 0, alpha: 0.3), isSystem: true)
    }
}
