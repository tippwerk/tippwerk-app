import SwiftUI

/// Open-source licenses and attributions for every bundled & optional component.
struct LicensesView: View {
    private struct Item: Identifiable {
        let id = UUID()
        let name: String
        let license: String
        let detail: LocalizedStringKey
        let url: String
    }

    private static let items: [Item] = [
        Item(name: "AOSP LatinIME", license: "Apache License 2.0",
             detail: "C++ dictionary, typo-correction and learning engine plus base dictionaries (Android Open Source Project).",
             url: "https://android.googlesource.com/platform/packages/inputmethods/LatinIME"),
        Item(name: "llama.cpp / ggml", license: "MIT License",
             detail: "Local on-device CPU inference for GGUF language models.",
             url: "https://github.com/ggml-org/llama.cpp"),
        Item(name: "FineWeb-2 (HuggingFaceFW/fineweb-2)", license: "ODC-By 1.0",
             detail: "Web text corpus used to train Tippwerk’s German language model.",
             url: "https://huggingface.co/datasets/HuggingFaceFW/fineweb-2"),
        Item(name: "Wikipedia (wikimedia/wikipedia)", license: "CC BY-SA 4.0",
             detail: "German Wikipedia articles used as training data for the language model.",
             url: "https://huggingface.co/datasets/wikimedia/wikipedia"),
        Item(name: "OPUS-100 & OpenAssistant OASST2", license: "Source licenses / Apache 2.0",
             detail: "Short dialogue and chat sentences used as training data for the language model.",
             url: "https://huggingface.co/datasets/Helsinki-NLP/opus-100"),
        Item(name: "DistilGPT-2 (distilbert/distilgpt2)", license: "Apache License 2.0",
             detail: "English language model for contextual autocorrect and next-word prediction.",
             url: "https://huggingface.co/distilbert/distilgpt2"),
        Item(name: "Helium314 / Leipzig Corpora (de_extended.dict)", license: "CC BY 4.0",
             detail: "Extended German dictionary (1.34M words) based on the Leipzig Corpora.",
             url: "https://codeberg.org/Helium314/aosp-dictionaries"),
        Item(name: "NVIDIA Parakeet TDT 0.6B v3 & FluidAudio", license: "CC BY 4.0 / Apache 2.0",
             detail: "Optional offline speech recognition running on the Apple Neural Engine.",
             url: "https://github.com/FluidInference/FluidAudio"),
        Item(name: "GitHub gemoji & Unicode CLDR", license: "MIT / Unicode License",
             detail: "Emoji categories and multilingual emoji search keywords.",
             url: "https://github.com/github/gemoji"),
        Item(name: "swipe.futo.org training dataset", license: "MIT License",
             detail: "Open dataset of human swipe gestures used to train Tippwerk’s Core ML swipe model.",
             url: "https://huggingface.co/datasets/futo-org/swipe.futo.org"),
        Item(name: "Catppuccin", license: "MIT License",
             detail: "Color palette for the Catppuccin theme (Mocha & Latte).",
             url: "https://github.com/catppuccin/catppuccin"),
    ]

    var body: some View {
        List(Self.items) { item in
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(item.name).fontWeight(.semibold)
                    Spacer()
                    Text(item.license)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text(item.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let url = URL(string: item.url) {
                    Link(item.url, destination: url)
                        .font(.caption)
                }
            }
            .padding(.vertical, 4)
        }
        .navigationTitle("Licenses & Sources")
    }
}
