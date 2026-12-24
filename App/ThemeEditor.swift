import SwiftUI
import UniformTypeIdentifiers

extension Color {
    init(rgb hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// Custom theme editor: Easy mode (pick main + accent colour, automatic shades and optional
/// counterpart variant) and Advanced mode (all 7 colours per light/dark variant), with live preview.
/// Every change is saved right away (the keyboard picks it up the next time it appears).
struct ThemeEditorView: View {
    private enum EditorMode: String, CaseIterable { case easy, advanced }

    @State private var theme: CustomTheme
    @State private var mode: EditorMode = .easy
    @State private var dark = true
    @State private var autoTextColor = true
    @State private var autoCounterpart = true
    @State private var confirmDelete = false
    @State private var didSetVariant = false
    /// The name of the theme the editor switched away from with "Duplicate".
    @State private var duplicatedFrom: String?
    @AppStorage(KeyboardSettings.Key.keyBorders.rawValue, store: KeyboardSettings.defaults) private var keyBorders = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    init(id: String) {
        _theme = State(initialValue: CustomThemeStore.find(id)
                       ?? CustomTheme.from(themeId: "system", name: String(localized: "Custom theme")))
    }

    private var palette: CustomTheme.Palette { dark ? theme.dark : theme.light }

    private func color(_ kp: WritableKeyPath<CustomTheme.Palette, UInt32>) -> Binding<Color> {
        Binding(get: { Color(rgb: palette[keyPath: kp]) }, set: { new in
            let hex = CustomTheme.hex(UIColor(new))
            if dark { theme.dark[keyPath: kp] = hex } else { theme.light[keyPath: kp] = hex }
        })
    }

    private func applyEasy(key: UInt32? = nil, accent: UInt32? = nil, customLabel: UInt32? = nil) {
        let cur = palette
        let k = key ?? cur.key
        let a = accent ?? cur.accent
        let l: UInt32? = autoTextColor ? nil : (customLabel ?? cur.label)
        let derived = CustomTheme.Palette.derived(key: k, accent: a, label: l, dark: dark)
        if dark {
            theme.dark = derived
            if autoCounterpart {
                theme.light = CustomTheme.counterpartPalette(from: k, accent: a, targetDark: false)
            }
        } else {
            theme.light = derived
            if autoCounterpart {
                theme.dark = CustomTheme.counterpartPalette(from: k, accent: a, targetDark: true)
            }
        }
    }

    private var easyKeyColor: Binding<Color> {
        Binding(get: { Color(rgb: palette.key) }, set: { applyEasy(key: CustomTheme.hex(UIColor($0))) })
    }

    private var easyAccentColor: Binding<Color> {
        Binding(get: { Color(rgb: palette.accent) }, set: { applyEasy(accent: CustomTheme.hex(UIColor($0))) })
    }

    private var easyLabelColor: Binding<Color> {
        Binding(get: { Color(rgb: palette.label) }, set: {
            autoTextColor = false
            applyEasy(customLabel: CustomTheme.hex(UIColor($0)))
        })
    }

    private var colorFields: [(title: LocalizedStringKey, path: WritableKeyPath<CustomTheme.Palette, UInt32>)] {
        [("Keys", \.key), ("Special keys", \.specialKey), ("Pressed key", \.keyPressed),
         ("Key labels", \.label), ("Hints and space bar", \.secondaryLabel),
         ("Suggestion text", \.suggestion), ("Accent (swipe trail, selection)", \.accent)]
    }

    var body: some View {
        Form {
            Section {
                ThemePreview(palette: palette, dark: dark, keyBorders: keyBorders)
                    .listRowInsets(EdgeInsets())
            } header: {
                Text("Preview")
            }
            Section {
                TextField("Name", text: $theme.name)
                Picker("Mode", selection: $mode) {
                    Text("Simple").tag(EditorMode.easy)
                    Text("Advanced").tag(EditorMode.advanced)
                }
                .pickerStyle(.segmented)
            }
            Section {
                Picker("Variant", selection: $dark) {
                    Text("Dark").tag(true)
                    Text("Light").tag(false)
                }
                .pickerStyle(.segmented)
                if mode == .easy {
                    ColorPicker("Main color (keys)", selection: easyKeyColor, supportsOpacity: false)
                    ColorPicker("Accent color", selection: easyAccentColor, supportsOpacity: false)
                    Toggle("Automatic text contrast", isOn: Binding(get: { autoTextColor }, set: { on in
                        autoTextColor = on
                        if on { applyEasy() }
                    }))
                    if !autoTextColor {
                        ColorPicker("Text color", selection: easyLabelColor, supportsOpacity: false)
                    }
                    Toggle("Auto-generate opposite variant", isOn: Binding(get: { autoCounterpart }, set: { on in
                        autoCounterpart = on
                        if on { applyEasy() }
                    }))
                } else {
                    ForEach(colorFields, id: \.path) { field in
                        ColorPicker(field.title, selection: color(field.path), supportsOpacity: false)
                    }
                }
                Menu {
                    ForEach(ThemeInfo.available.filter { $0.id != theme.id }, id: \.id) { t in
                        Button(t.title) {
                            let p = CustomTheme.Palette(Theme.resolve(t.id, dark: dark), dark: dark)
                            if dark { theme.dark = p } else { theme.light = p }
                        }
                    }
                } label: {
                    Text("Copy colors from a theme")
                }
            } header: {
                Text("Colors")
            } footer: {
                if mode == .easy {
                    Text("Special keys, pressed states, hints and suggestions are shaded automatically from your main colors. Switch to Advanced anytime to fine-tune every detail.")
                } else {
                    Text("Themes follow the iOS light or dark mode. Set up both variants; the preview shows the selected one.")
                }
            }
            Section {
                // The editor continues with the copy (saved by onChange).
                Button("Duplicate") {
                    duplicatedFrom = theme.name
                    theme = theme.duplicate()
                }
                Button("Delete theme", role: .destructive) { confirmDelete = true }
            } footer: {
                if let duplicatedFrom {
                    Text("You’re now editing the copy. “\(duplicatedFrom)” stays as it was.")
                }
            }
        }
        .navigationTitle(theme.name.isEmpty ? String(localized: "Custom theme") : theme.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ShareLink(item: ThemeFileItem(theme: theme), preview: SharePreview(theme.name)) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
        .onAppear {
            if !didSetVariant { dark = colorScheme != .light; didSetVariant = true }
        }
        .onChange(of: theme) { _, new in CustomThemeStore.put(new) }
        .confirmationDialog("Delete theme?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                // Also puts the keyboard back on "System" if this theme was in use.
                CustomThemeStore.delete(theme.id)
                dismiss()
            }
        }
    }
}

/// A few keys and the suggestion strip in a theme's colours, over an approximation of the system
/// keyboard backdrop (the real keyboard has no own background, see D-014).
struct ThemePreview: View {
    let palette: CustomTheme.Palette
    let dark: Bool
    var keyBorders = true

    private let rows = [["q", "w", "e", "r", "t", "z", "u", "i", "o", "p"],
                        ["a", "s", "d", "f", "g", "h", "j", "k", "l"]]

    var body: some View {
        VStack(spacing: 8) {
            strip
            HStack(spacing: 5) {
                ForEach(Array(rows[0].enumerated()), id: \.offset) { i, k in key(k, hint: "\((i + 1) % 10)") }
            }
            HStack(spacing: 5) {
                ForEach(rows[1], id: \.self) { k in key(k, pressed: k == "f") }
            }
            .padding(.horizontal, 14)
            .overlay { trail }
            HStack(spacing: 5) {
                key(symbol: "shift", special: true).frame(width: 40)
                ForEach(["y", "x", "c", "v", "b", "n", "m"], id: \.self) { key($0) }
                key(symbol: "delete.left", special: true).frame(width: 40)
            }
            HStack(spacing: 5) {
                key("123", special: true).frame(width: 46)
                key(symbol: "face.smiling", special: true).frame(width: 36)
                space
                key(symbol: "return", special: true).frame(width: 70)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Color(rgb: CustomTheme.backdrop(dark: dark)))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Preview"))
    }

    private var strip: some View {
        HStack(spacing: 0) {
            Text(verbatim: "Hallo").foregroundStyle(Color(rgb: palette.suggestion)).frame(maxWidth: .infinity)
            Divider().frame(height: 18)
            Text(verbatim: "Haus").bold().foregroundStyle(Color(rgb: palette.label)).frame(maxWidth: .infinity)
            Divider().frame(height: 18)
            Text(verbatim: "Hand").foregroundStyle(Color(rgb: palette.suggestion)).frame(maxWidth: .infinity)
        }
        .font(.system(size: 16))
        .frame(height: 30)
    }

    private var trail: some View {
        GeometryReader { g in
            let p0 = CGPoint(x: g.size.width * 0.12, y: g.size.height * 0.6)
            let ctrl = CGPoint(x: g.size.width * 0.35, y: -g.size.height * 0.4)
            let p1 = CGPoint(x: g.size.width * 0.62, y: g.size.height * 0.5)
            let steps = 24
            let points = (0...steps).map { i -> CGPoint in
                let t = CGFloat(i) / CGFloat(steps)
                let mt = 1 - t
                return CGPoint(
                    x: mt * mt * p0.x + 2 * mt * t * ctrl.x + t * t * p1.x,
                    y: mt * mt * p0.y + 2 * mt * t * ctrl.y + t * t * p1.y
                )
            }
            Path(SwipeTrail.path(from: points, maxLength: nil))
                .fill(Color(rgb: palette.accent).opacity(0.78))
        }
        .allowsHitTesting(false)
    }

    private func background(special: Bool, pressed: Bool = false, always: Bool = false) -> some View {
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(Color(rgb: pressed ? palette.keyPressed : special ? palette.specialKey : palette.key))
            .shadow(color: .black.opacity(dark ? 0.5 : 0.3), radius: 0, x: 0, y: 1)
            .opacity(keyBorders || always || pressed ? 1 : 0)
    }

    private func key(_ text: String, hint: String? = nil, special: Bool = false, pressed: Bool = false) -> some View {
        Text(verbatim: text)
            .font(.system(size: text.count > 1 ? 14 : 19))
            .foregroundStyle(Color(rgb: palette.label))
            .frame(maxWidth: .infinity, minHeight: 38)
            .overlay(alignment: .topTrailing) {
                if let hint {
                    Text(verbatim: hint).font(.system(size: 8)).foregroundStyle(Color(rgb: palette.secondaryLabel))
                        .padding(.top, 2).padding(.trailing, 3)
                }
            }
            .background(background(special: special, pressed: pressed))
    }

    private func key(symbol: String, special: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15))
            .foregroundStyle(Color(rgb: palette.label))
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(background(special: special))
    }

    private var space: some View {
        Text(verbatim: "Tippwerk DE")
            .font(.system(size: 13))
            .foregroundStyle(Color(rgb: palette.secondaryLabel))
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(background(special: false, always: true))
    }
}

/// A custom theme as a shareable JSON file (`CustomTheme.fileData`), for ShareLink.
struct ThemeFileItem: Transferable {
    let theme: CustomTheme

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { item in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(item.theme.fileName).appendingPathExtension("json")
            try item.theme.fileData().write(to: url)
            return SentTransferredFile(url)
        }
    }
}
