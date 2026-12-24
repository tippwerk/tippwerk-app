import SwiftUI

/// One text field per interesting UITextInputTraits combination, to check what the keyboard
/// does with each (autocorrect, auto-caps, page, return key label, system takeover).
struct TestFieldsView: View {
    struct Spec: Identifiable {
        let id = UUID()
        let title: String
        let expect: String
        var keyboard: UIKeyboardType = .default
        var content: UITextContentType?
        var caps: TextInputAutocapitalization? = nil
        var noAutocorrect = false
        var secure = false
        var submit: SubmitLabel = .return
    }

    private static let groups: [(String, [Spec])] = [
        (String(localized: "Text"), [
            Spec(title: String(localized: "Default"), expect: String(localized: "Auto-correction, sentence capitalization")),
            Spec(title: String(localized: "Auto-correction off"), expect: String(localized: "Suggestions on, no automatic correction"), noAutocorrect: true),
            Spec(title: String(localized: "No capitalization"), expect: String(localized: "No auto-shift"), caps: .never),
            Spec(title: String(localized: "Name (words capitalized)"), expect: String(localized: "Every word capitalized"), content: .name, caps: .words),
            Spec(title: String(localized: "ALL CAPS"), expect: String(localized: "Shift stays on"), caps: .characters),
            Spec(title: String(localized: "Address"), expect: String(localized: "Street name"), content: .fullStreetAddress, caps: .words),
        ]),
        (String(localized: "Accounts"), [
            Spec(title: String(localized: "Email"), expect: String(localized: "No correction, no auto-shift"),
                 keyboard: .emailAddress, content: .emailAddress, caps: .never, noAutocorrect: true),
            Spec(title: String(localized: "Username"), expect: String(localized: "No correction"), content: .username, caps: .never, noAutocorrect: true),
            Spec(title: String(localized: "Password"), expect: String(localized: "iOS switches to the system keyboard"), content: .password, secure: true),
            Spec(title: String(localized: "New password"), expect: String(localized: "iOS switches to the system keyboard"), content: .newPassword, secure: true),
            Spec(title: String(localized: "One-time code (SMS)"), expect: String(localized: "Numbers"), keyboard: .numberPad, content: .oneTimeCode),
        ]),
        (String(localized: "Web"), [
            Spec(title: String(localized: "URL"), expect: String(localized: "No correction"), keyboard: .URL, content: .URL, caps: .never, noAutocorrect: true),
            Spec(title: String(localized: "Web search"), expect: String(localized: "Return = “Search”"), keyboard: .webSearch, submit: .search),
            Spec(title: String(localized: "Twitter/Social"), expect: String(localized: "@ and # available"), keyboard: .twitter),
            Spec(title: String(localized: "ASCII only"), expect: String(localized: "No umlauts needed"), keyboard: .asciiCapable),
        ]),
        (String(localized: "Numbers"), [
            Spec(title: String(localized: "Digits"), expect: String(localized: "Number pad"), keyboard: .numberPad),
            Spec(title: String(localized: "Decimal"), expect: String(localized: "Number pad with decimal separator"), keyboard: .decimalPad),
            Spec(title: String(localized: "Phone"), expect: String(localized: "iOS always shows the system keyboard here"), keyboard: .phonePad, content: .telephoneNumber),
            Spec(title: String(localized: "Numbers & punctuation"), expect: String(localized: "Symbols page"), keyboard: .numbersAndPunctuation),
            Spec(title: String(localized: "Credit card"), expect: String(localized: "Digits"), keyboard: .numberPad, content: .creditCardNumber),
        ]),
        (String(localized: "Return key"), [
            Spec(title: String(localized: "Send"), expect: String(localized: "Return = “Send”"), submit: .send),
            Spec(title: String(localized: "Next"), expect: String(localized: "Return = “Next”"), submit: .next),
            Spec(title: String(localized: "Done"), expect: String(localized: "Return = “Done”"), submit: .done),
            Spec(title: String(localized: "Go"), expect: String(localized: "Return = “Go”"), submit: .go),
        ]),
    ]

    @State private var values: [UUID: String] = [:]
    @State private var multiline = ""

    var body: some View {
        Form {
            ForEach(Self.groups, id: \.0) { group in
                Section(group.0) {
                    ForEach(group.1) { spec in field(spec) }
                }
            }
            Section("Multiline") {
                TextEditor(text: $multiline).frame(minHeight: 120)
            }
        }
        .navigationTitle("Test Fields")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func field(_ spec: Spec) -> some View {
        let binding = Binding(get: { values[spec.id] ?? "" }, set: { values[spec.id] = $0 })
        VStack(alignment: .leading, spacing: 2) {
            Group {
                if spec.secure {
                    SecureField(spec.title, text: binding)
                } else {
                    TextField(spec.title, text: binding)
                }
            }
            .keyboardType(spec.keyboard)
            .textContentType(spec.content)
            .textInputAutocapitalization(spec.caps)
            .autocorrectionDisabled(spec.noAutocorrect)
            .submitLabel(spec.submit)
            Text(spec.expect).font(.caption).foregroundStyle(.secondary)
        }
    }
}
