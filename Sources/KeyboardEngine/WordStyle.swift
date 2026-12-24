import Foundation

/// Word styles: decorative Unicode "fonts" (mathematical alphanumerics, enclosed and
/// fullwidth forms, small capitals, combining strokes). Letters with diacritics keep their marks
/// as combining characters on the styled base letter.
public enum WordStyle: String, CaseIterable, Sendable {
    case bold, italic, boldItalic, sansBold, script, fraktur, doubleStruck, monospace
    case circled, squared, fullwidth, smallCaps, strikethrough, underline

    public var title: String {
        switch self {
        case .bold: return "Fett"
        case .italic: return "Kursiv"
        case .boldItalic: return "Fett kursiv"
        case .sansBold: return "Serifenlos fett"
        case .script: return "Schreibschrift"
        case .fraktur: return "Fraktur"
        case .doubleStruck: return "Doppelstrich"
        case .monospace: return "Schreibmaschine"
        case .circled: return "Kreise"
        case .squared: return "Quadrate"
        case .fullwidth: return "Breit"
        case .smallCaps: return "Kapitälchen"
        case .strikethrough: return "Durchgestrichen"
        case .underline: return "Unterstrichen"
        }
    }

    /// Mathematical alphanumeric bases: (A, a, 0) code points.
    private var math: (upper: UInt32, lower: UInt32, digit: UInt32?)? {
        switch self {
        case .bold: return (0x1D400, 0x1D41A, 0x1D7CE)
        case .italic: return (0x1D434, 0x1D44E, nil)
        case .boldItalic: return (0x1D468, 0x1D482, nil)
        case .sansBold: return (0x1D5D4, 0x1D5EE, 0x1D7EC)
        case .script: return (0x1D49C, 0x1D4B6, nil)
        case .fraktur: return (0x1D504, 0x1D51E, nil)
        case .doubleStruck: return (0x1D538, 0x1D552, 0x1D7D8)
        case .monospace: return (0x1D670, 0x1D68A, 0x1D7F6)
        default: return nil
        }
    }

    /// Letters that Unicode encodes in the Letterlike Symbols block instead (holes in the math ranges).
    private var holes: [Character: UInt32] {
        switch self {
        case .italic: return ["h": 0x210E]
        case .script: return ["B": 0x212C, "E": 0x2130, "F": 0x2131, "H": 0x210B, "I": 0x2110, "L": 0x2112,
                              "M": 0x2133, "R": 0x211B, "e": 0x212F, "g": 0x210A, "o": 0x2134]
        case .fraktur: return ["C": 0x212D, "H": 0x210C, "I": 0x2111, "R": 0x211C, "Z": 0x2128]
        case .doubleStruck: return ["C": 0x2102, "H": 0x210D, "N": 0x2115, "P": 0x2119, "Q": 0x211A, "R": 0x211D, "Z": 0x2124]
        default: return [:]
        }
    }

    private static let smallCapLetters = Array("ᴀʙᴄᴅᴇꜰɢʜɪᴊᴋʟᴍɴᴏᴘǫʀsᴛᴜᴠᴡxʏᴢ")

    private func scalar(_ v: UInt32) -> String { Unicode.Scalar(v).map { String(Character($0)) } ?? "" }

    /// One base scalar (no marks) in this style, or nil to keep it.
    private func styleBase(_ u: Unicode.Scalar) -> String? {
        let v = u.value
        let isUpper = (0x41...0x5A).contains(v), isLower = (0x61...0x7A).contains(v), isDigit = (0x30...0x39).contains(v)
        if let hole = holes[Character(u)] { return scalar(hole) }
        if let m = math {
            if isUpper { return scalar(m.upper + v - 0x41) }
            if isLower { return scalar(m.lower + v - 0x61) }
            if isDigit, let d = m.digit { return scalar(d + v - 0x30) }
            return nil
        }
        switch self {
        case .circled:
            if isUpper { return scalar(0x24B6 + v - 0x41) }
            if isLower { return scalar(0x24D0 + v - 0x61) }
            if v == 0x30 { return scalar(0x24EA) }
            if isDigit { return scalar(0x2460 + v - 0x31) }
        case .squared:
            if isUpper { return scalar(0x1F130 + v - 0x41) }
            if isLower { return scalar(0x1F130 + v - 0x61) }
        case .fullwidth:
            if (0x21...0x7E).contains(v) { return scalar(v + 0xFEE0) }
            if v == 0x20 { return "\u{3000}" }
        case .smallCaps:
            if isLower { return String(Self.smallCapLetters[Int(v - 0x61)]) }
        default: break
        }
        return nil
    }

    /// `text` in this style.
    public func apply(_ text: String) -> String {
        var out = ""
        for ch in text {
            switch self {
            case .strikethrough, .underline:
                out.append(ch)
                if !ch.isWhitespace && !ch.isNewline { out.append(self == .strikethrough ? "\u{0336}" : "\u{0332}") }
                continue
            default: break
            }
            let parts = String(ch).decomposedStringWithCanonicalMapping.unicodeScalars
            guard let base = parts.first, let styled = styleBase(base) else { out.append(ch); continue }
            out += styled
            for mark in parts.dropFirst() { out.unicodeScalars.append(mark) }
        }
        return out
    }
}
