<p align="center">
  <img src="art/readme/icon.png" width="128" alt="Tippwerk app icon">
</p>

# Tippwerk

**A keyboard for iOS that runs entirely on the device.**

Tippwerk is an iOS keyboard extension with autocorrect, suggestions, swipe typing, voice input and
its own German language model. Dictionary lookup and learning use the AOSP LatinIME C++ core
(Apache 2.0); everything around it, from the input logic to the language model and swipe
decoders, is written for this project in Swift and C++, plus models trained for it.

Everything runs on the device. The keyboard contains no networking code; the app only goes online
to download the optional speech model.

## Features

**Typing**
- Autocorrect in three strengths. Like iOS, backspace right after a correction removes only the
  space and offers what you typed first in the strip; tapping it undoes the correction and
  learns the word.
- German autocorrect with a language model: it reads the letters you typed in context and names
  the word you meant, including the keys next to each touch. It also fixes real-word slips
  ("ist win" → "ein"), missing or mis-hit spaces ("ichbin" → "ich bin") and noun capitals
  ("das essen" → "Essen"). Correct words at the start of a text and words of other enabled
  languages stay as typed.
- Three suggestions above the keys, with whole-word completions while typing and next-word
  predictions from the language model and your own word sequences. Long-press a suggestion to
  block the word.
- Learns new words and word pairs per language (a word you keep counts after its second use).
  Browse, search, forget or block learned words in the app. Personal dictionary and per-language
  shortcuts.
- Swipe typing: a layout-independent neural decoder (Core ML, trained on the open
  swipe.futo.org data set) with an elastic-matching decoder as fallback.
- Voice input on the device with NVIDIA Parakeet TDT v3 (optional ~470 MB download; iOS 26 or
  later, needs Full Access). The keyboard records with the app's microphone permission and
  transcribes in place, without switching apps.
- Spelling help per language: ue/oe/ae → ü/ö/ä and ss → ß (German), never auto-correcting typed
  accents away, and adding missing accents even when the word without them exists in another
  enabled language ("fur" → "für").
- Search fields and fields without auto-capitalisation stay in lower case.
- Auto-capitalisation, double-space period, smart punctuation spacing, keys likely to come next
  grow slightly ("smart hit zone"), word styles (bold, italic, script, fraktur, …) using Unicode
  letters.

**Languages and layouts**
- Dictionaries for German, English, Spanish, French, Italian, Portuguese (BR) and Russian, with a
  modern extended German dictionary (1.34 M words). Language models for German (own) and English
  (DistilGPT-2). Multilingual typing is optional.
- Per-language layouts: QWERTZ, QWERTY, AZERTY, Dvorak, Colemak, Colemak-DH and Workman.
  Configurable long-press alternatives.
- Number pad for number and phone fields. The return key follows the text field like the iOS 26
  keyboard (→ go, › next, ↑ send, ✓ done, search).
- Import your own dictionaries and GGUF language models, plus additional dictionaries per
  language next to the main one.

**Keyboard**
- Emoji panel laid out like the iOS emoji keyboard: categories, recents, skin tones and search
  with keywords in all bundled languages.
- Action bar: text editing (cursor by character, word and line; copy, cut, paste), undo/redo, keyboard modes,
  resize, language switch, word styles, theme picker, arrow keys, settings. You choose which
  actions appear.
- Normal, one-handed and split keyboard (per orientation); resize by dragging in the keyboard
  or in the app.
- Space-bar cursor control, hold space to switch language, swipe delete (swipe back
  or tap ↺ in the suggestions to restore), swipe down on the suggestions to hide the keyboard. In login fields an AutoFill chip switches to the system
  keyboard.
- Themes, dark mode first: System, Tippwerk (graphite and signal orange), Wortlaut (green-black
  and mint), Black, Catppuccin and more. Optionally the return key in the accent colour in every
  field. Key previews, haptics and sounds.
- Custom themes: an editor for every key, label and accent colour (light and dark variant, live
  preview); themes can be shared as files and imported.

**App**
- Setup wizard and settings with search: languages, layouts, typing, swipe, predictions, voice,
  actions, theme.
- Full backup and restore in one file: settings, personal dictionary, blocked words, custom
  themes, learned words and imported dictionaries.
- Test fields for every keyboard and content type, and a performance page with timings measured
  in the keyboard.
- Optional typing log (off by default, stays on the device unless you export it) to measure and
  improve autocorrect on real typing.
- UI in German and English.
- Free, no in-app purchases, no locked features.

## How it works

```
App/        SwiftUI container app (settings, models, learned words, test fields, licenses)
Keyboard/   UIKit keyboard extension (KeyboardViewController, views, panels, emoji, voice)
Shared/     code used by both: settings in the App Group, themes, actions, imports
Sources/
  LatinCore/       AOSP LatinIME C++ core (dictionaries, proximity, user history) + C bridge
  LatinLM/         C++ bridge over llama.cpp: context scoring, next words, in-model correction
  KeyboardEngine/  Swift engine: layouts, suggestions, autocorrect, swipe decoders, input logic,
                   learning (UIKit-free, unit-tested on macOS)
  lmtest/          macOS tool: benchmarks and autocorrect evaluations (synthetic and real typing)
scripts/    model training (Modal), typo data, evaluation helpers, release scripts
```

- `Sources/LatinCore/upstream` points into a sparse checkout of AOSP LatinIME
  (`vendor/aosp-latinime`), compiled for Apple platforms by SwiftPM.
- The German language model is a small Llama-architecture model trained from scratch on open data
  (FineWeb-2, Wikipedia, OPUS, OASST2) and fine-tuned to correct typos from the typed letters and
  touch points. See [scripts/LM_TRAINING.md](scripts/LM_TRAINING.md).
- Settings live in an App Group shared by the app and the keyboard. With Full Access, so do the
  learned words; the app restores them through a staging folder the keyboard takes over.

## iOS limitations

Third-party keyboards on iOS cannot:
- appear in password fields or show Password AutoFill;
- insert images, stickers or Genmoji;
- use "Select All";
- change the globe/dictation bar below the keyboard.

Reading the clipboard, copy/cut, haptics, voice input and learned-word backups need **Allow Full
Access**. Even with Full Access, nothing leaves the device.

## Build

Requirements: Xcode 26 or newer, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an Apple
Developer account (a free one works, but its apps expire after 7 days).

```sh
git clone <this repo>
cd Tippwerk
cp Config/Local.example.xcconfig Config/Local.xcconfig   # your team ID + bundle ID
scripts/fetch-deps.sh            # AOSP LatinIME + dictionaries, llama.cpp, German extended dictionary, DistilGPT-2
swift test                       # engine tests on macOS
xcodegen generate
open Tippwerk.xcodeproj          # pick your iPhone, Run
```

`Config/Local.xcconfig` is git-ignored. It sets the app's bundle ID (default `app.tippwerk`); the
keyboard becomes `<id>.keyboard` and the App Group `group.<id>`.

The German language model (`models/open/de_tippwerk_q4_0_emb8.gguf`) and the swipe model
(`models/open/TippwerkSwipe.mlpackage`) are not downloaded by `fetch-deps.sh`; they come from
`scripts/train_tippwerk_lm.py` and `scripts/train_neural_swipe.py`. Without them the keyboard
builds and works with dictionary autocorrect and the elastic swipe decoder.

`scripts/testflight.sh` archives a Release build and uploads it to TestFlight
(`APP_BUNDLE_ID=… scripts/testflight.sh` for another bundle ID).

## Install without building (sideloading)

`scripts/build-unsigned-ipa.sh` builds `build/ipa/Tippwerk.ipa`, ad-hoc signed with the App Group
entitlement, so AltStore, SideStore or Sideloadly can re-sign it with your Apple ID and app and
keyboard still share their settings. GitHub Actions (`.github/workflows/build-ipa.yml`) builds it
on every push to `main`; a tag `vX.Y.Z` (matching `MARKETING_VERSION`) publishes a release and an
AltStore/SideStore source on GitHub Pages.

## Enable on the iPhone

Settings → General → Keyboard → Keyboards → Add New Keyboard → "Tippwerk". Optionally turn on
"Allow Full Access". In any text field, long-press 🌐 and pick the keyboard.

## Credits

Also listed in the app under "Licenses & sources".

- [AOSP LatinIME](https://android.googlesource.com/platform/packages/inputmethods/LatinIME):
  C++ dictionary and learning engine and base dictionaries (Apache 2.0).
- [llama.cpp / ggml](https://github.com/ggml-org/llama.cpp) (MIT) runs the language models.
- German model training data: [FineWeb-2](https://huggingface.co/datasets/HuggingFaceFW/fineweb-2)
  (ODC-By 1.0), [Wikipedia](https://huggingface.co/datasets/wikimedia/wikipedia) (CC BY-SA 4.0),
  [OPUS-100](https://huggingface.co/datasets/Helsinki-NLP/opus-100) and OpenAssistant OASST2
  (Apache 2.0).
- English model: [DistilGPT-2](https://huggingface.co/distilbert/distilgpt2) (Apache 2.0).
- Extended German dictionary: [Helium314 aosp-dictionaries](https://codeberg.org/Helium314/aosp-dictionaries),
  based on the Leipzig Corpora (CC BY 4.0).
- Swipe model trained on [swipe.futo.org](https://huggingface.co/datasets/futo-org/swipe.futo.org) (MIT).
- Voice input: [Parakeet TDT 0.6B v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) by NVIDIA
  (CC BY 4.0), downloaded in the app, run with [FluidAudio](https://github.com/FluidInference/FluidAudio)
  (Apache 2.0).
- Emoji data: [gemoji](https://github.com/github/gemoji) (MIT) and Unicode CLDR annotations.

Licensed under the [Apache License 2.0](LICENSE.md).
