import UIKit

/// A theme made in the app's theme editor: the colours `Theme` uses, once for light and once for
/// dark mode (like the presets, it follows the system appearance; see D-014). Stored as JSON in
/// the App Group (`KeyboardSettings.Key.customThemes`) so the keyboard resolves it by id.
struct CustomTheme: Codable, Identifiable, Equatable {
    static let idPrefix = "custom."

    var id: String
    var name: String
    var light: Palette
    var dark: Palette

    /// Colours as 0xRRGGBB; in JSON as "#RRGGBB".
    struct Palette: Codable, Equatable {
        var key: UInt32
        var specialKey: UInt32
        var keyPressed: UInt32
        var label: UInt32
        var secondaryLabel: UInt32
        var accent: UInt32
        var suggestion: UInt32

        enum CodingKeys: String, CodingKey {
            case key, specialKey, keyPressed, label, secondaryLabel, accent, suggestion
        }

        init(key: UInt32, specialKey: UInt32, keyPressed: UInt32, label: UInt32, secondaryLabel: UInt32,
             accent: UInt32, suggestion: UInt32) {
            self.key = key; self.specialKey = specialKey; self.keyPressed = keyPressed; self.label = label
            self.secondaryLabel = secondaryLabel; self.accent = accent; self.suggestion = suggestion
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            func hex(_ k: CodingKeys) throws -> UInt32 {
                let s = try c.decode(String.self, forKey: k)
                guard let v = CustomTheme.parseHex(s) else {
                    throw DecodingError.dataCorruptedError(forKey: k, in: c, debugDescription: "Not a #RRGGBB colour: \(s)")
                }
                return v
            }
            self.init(key: try hex(.key), specialKey: try hex(.specialKey), keyPressed: try hex(.keyPressed),
                      label: try hex(.label), secondaryLabel: try hex(.secondaryLabel), accent: try hex(.accent),
                      suggestion: try hex(.suggestion))
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            for (k, v) in [(CodingKeys.key, key), (.specialKey, specialKey), (.keyPressed, keyPressed), (.label, label),
                           (.secondaryLabel, secondaryLabel), (.accent, accent), (.suggestion, suggestion)] {
                try c.encode(String(format: "#%06X", v & 0xFFFFFF), forKey: k)
            }
        }

        /// The colours of a resolved theme. Translucent ones (secondary label, suggestion text) are
        /// flattened over what they are drawn on: the key, or the system keyboard backdrop.
        init(_ t: Theme, dark: Bool) {
            let backdrop = CustomTheme.backdrop(dark: dark)
            self.init(key: CustomTheme.hex(t.key), specialKey: CustomTheme.hex(t.specialKey),
                      keyPressed: CustomTheme.hex(t.keyPressed), label: CustomTheme.hex(t.label),
                      secondaryLabel: CustomTheme.hex(t.secondaryLabel, over: CustomTheme.hex(t.key)),
                      accent: CustomTheme.hex(t.accent), suggestion: CustomTheme.hex(t.suggestion, over: backdrop))
        }

        /// Derives a complete, balanced 7-colour palette from just a main key colour, an accent
        /// colour, and an optional text colour (auto-contrasted when nil).
        static func derived(key: UInt32, accent: UInt32, label customLabel: UInt32? = nil, dark: Bool) -> Palette {
            let lum = CustomTheme.luminance(key)
            let isDarkKey = lum < 0.52
            let label = customLabel ?? (isDarkKey ? 0xFFFFFF : 0x141416)
            let specialKey: UInt32 = isDarkKey
                ? CustomTheme.adjustHSB(key, satMul: 1.08, briMul: 0.68, briDelta: -0.02, minBri: 0.12, maxBri: 0.85)
                : CustomTheme.adjustHSB(key, satMul: 1.15, briMul: 0.87, briDelta: -0.02, minBri: 0.55, maxBri: 0.92)
            let keyPressed: UInt32 = isDarkKey
                ? CustomTheme.blend(key, toward: label, fraction: 0.22)
                : CustomTheme.blend(key, toward: 0x000000, fraction: 0.14)
            let secondaryLabel = CustomTheme.blend(label, toward: key, fraction: 0.42)
            let backdrop = CustomTheme.backdrop(dark: dark)
            let suggestion = CustomTheme.blend(label, toward: backdrop, fraction: 0.22)
            return Palette(key: key, specialKey: specialKey, keyPressed: keyPressed,
                           label: label, secondaryLabel: secondaryLabel, accent: accent, suggestion: suggestion)
        }
    }

    /// Derives a harmonious opposite-appearance palette (dark ↔ light) preserving the hue family.
    static func counterpartPalette(from key: UInt32, accent: UInt32, targetDark: Bool) -> Palette {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        Theme.rgb(key).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let counterpartKey: UInt32
        if targetDark {
            let ns = min(max(s * 0.75, s > 0.04 ? 0.14 : 0), 0.38)
            counterpartKey = hex(UIColor(hue: h, saturation: ns, brightness: 0.25, alpha: 1))
        } else {
            let ns = min(s * 0.22, 0.14)
            counterpartKey = hex(UIColor(hue: h, saturation: ns, brightness: 0.97, alpha: 1))
        }
        var ah: CGFloat = 0, asat: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        Theme.rgb(accent).getHue(&ah, saturation: &asat, brightness: &ab, alpha: &aa)
        let counterpartAccent = targetDark
            ? hex(UIColor(hue: ah, saturation: min(asat, 0.85), brightness: max(ab, 0.78), alpha: 1))
            : hex(UIColor(hue: ah, saturation: min(max(asat, 0.55), 0.92), brightness: min(ab, 0.78), alpha: 1))
        return Palette.derived(key: counterpartKey, accent: counterpartAccent, label: nil, dark: targetDark)
    }

    static func luminance(_ rgb: UInt32) -> CGFloat {
        let r = CGFloat((rgb >> 16) & 0xFF) / 255
        let g = CGFloat((rgb >> 8) & 0xFF) / 255
        let b = CGFloat(rgb & 0xFF) / 255
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    static func blend(_ a: UInt32, toward b: UInt32, fraction t: CGFloat) -> UInt32 {
        let t = min(max(t, 0), 1)
        func ch(_ shift: UInt32) -> UInt32 {
            let va = CGFloat((a >> shift) & 0xFF)
            let vb = CGFloat((b >> shift) & 0xFF)
            return UInt32((va + (vb - va) * t).rounded()) & 0xFF
        }
        return ch(16) << 16 | ch(8) << 8 | ch(0)
    }

    static func adjustHSB(_ rgb: UInt32, satMul: CGFloat, briMul: CGFloat, briDelta: CGFloat,
                          minBri: CGFloat, maxBri: CGFloat) -> UInt32 {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        Theme.rgb(rgb).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        let ns = min(max(s * satMul, 0), 1)
        let nb = min(max(b * briMul + briDelta, minBri), maxBri)
        return hex(UIColor(hue: h, saturation: ns, brightness: nb, alpha: 1))
    }

    func theme(dark isDark: Bool) -> Theme {
        let p = isDark ? dark : light
        return Theme(key: Theme.rgb(p.key), specialKey: Theme.rgb(p.specialKey), keyPressed: Theme.rgb(p.keyPressed),
                     label: Theme.rgb(p.label), secondaryLabel: Theme.rgb(p.secondaryLabel), accent: Theme.rgb(p.accent),
                     shadow: UIColor(white: 0, alpha: isDark ? 0.5 : 0.3), suggestionColor: Theme.rgb(p.suggestion))
    }

    /// A new custom theme with a preset's (or another custom theme's) colours.
    static func from(themeId: String, name: String) -> CustomTheme {
        CustomTheme(id: idPrefix + UUID().uuidString, name: name,
                    light: Palette(Theme.resolve(themeId, dark: false), dark: false),
                    dark: Palette(Theme.resolve(themeId, dark: true), dark: true))
    }

    /// A copy with a new id, named "<name> (Kopie)".
    func duplicate() -> CustomTheme {
        CustomTheme(id: Self.idPrefix + UUID().uuidString, name: String(localized: "\(name) (copy)"), light: light, dark: dark)
    }

    /// Approximate system keyboard backdrop behind our transparent view (for flattening and previews).
    static func backdrop(dark: Bool) -> UInt32 { dark ? 0x191919 : 0xD1D3D9 }

    static func hex(_ c: UIColor, over background: UInt32? = nil) -> UInt32 {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if !c.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var w: CGFloat = 0
            c.getWhite(&w, alpha: &a)
            r = w; g = w; b = w
        }
        if let bg = background, a < 1 {
            func mix(_ v: CGFloat, _ shift: UInt32) -> CGFloat { v * a + CGFloat((bg >> shift) & 0xFF) / 255 * (1 - a) }
            r = mix(r, 16); g = mix(g, 8); b = mix(b, 0)
        }
        func byte(_ v: CGFloat) -> UInt32 { UInt32((min(max(v, 0), 1) * 255).rounded()) }
        return byte(r) << 16 | byte(g) << 8 | byte(b)
    }

    static func parseHex(_ s: String) -> UInt32? {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("#") { t.removeFirst() }
        guard t.count == 6, let v = UInt32(t, radix: 16) else { return nil }
        return v
    }
}

/// The custom themes in the App Group (a JSON array as a string, so the settings backup carries it).
enum CustomThemeStore {
    static var all: [CustomTheme] { decode(KeyboardSettings.defaults.string(forKey: KeyboardSettings.Key.customThemes.rawValue)) }

    static func decode(_ json: String?) -> [CustomTheme] {
        guard let data = json?.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([CustomTheme].self, from: data)) ?? []
    }

    static func find(_ id: String) -> CustomTheme? { all.first { $0.id == id } }

    static func save(_ themes: [CustomTheme]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(themes), let json = String(data: data, encoding: .utf8) else { return }
        KeyboardSettings.defaults.set(json, forKey: KeyboardSettings.Key.customThemes.rawValue)
    }

    /// Inserts or replaces (by id).
    static func put(_ theme: CustomTheme) {
        var list = all
        if let i = list.firstIndex(where: { $0.id == theme.id }) { list[i] = theme } else { list.append(theme) }
        save(list)
    }

    /// Deletes a theme; if it was active, the keyboard falls back to the default theme.
    static func delete(_ id: String) {
        save(all.filter { $0.id != id })
        let key = KeyboardSettings.Key.theme.rawValue
        if KeyboardSettings.defaults.string(forKey: key) == id { KeyboardSettings.defaults.set(ThemeInfo.defaultId, forKey: key) }
    }
}

/// Theme files for sharing: {"format": "tippwerk-theme", "version": 1, "name", "light", "dark"}.
extension CustomTheme {
    static let fileFormat = "tippwerk-theme"

    private struct File: Codable {
        var format: String
        var version: Int
        var name: String
        var light: Palette
        var dark: Palette
    }

    enum FileError: LocalizedError {
        case notATheme, newerVersion
        var errorDescription: String? {
            switch self {
            case .notATheme: return String(localized: "This file is not a Tippwerk theme.")
            case .newerVersion: return String(localized: "This theme is from a newer version of the app.")
            }
        }
    }

    func fileData() throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try enc.encode(File(format: Self.fileFormat, version: 1, name: name, light: light, dark: dark))
    }

    /// File name without extension (characters that file systems reject replaced).
    var fileName: String {
        let n = name.components(separatedBy: CharacterSet(charactersIn: "/\\:?*\"<>|")).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? "Tippwerk-Design" : n
    }

    /// Validates a theme file; the imported theme gets a new id.
    static func fromFile(_ data: Data) throws -> CustomTheme {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["format"] as? String == fileFormat else { throw FileError.notATheme }
        guard (obj["version"] as? Int ?? 0) <= 1 else { throw FileError.newerVersion }
        guard let f = try? JSONDecoder().decode(File.self, from: data) else { throw FileError.notATheme }
        var name = f.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { name = String(localized: "Custom theme") }
        return CustomTheme(id: idPrefix + UUID().uuidString, name: String(name.prefix(60)), light: f.light, dark: f.dark)
    }
}
