# Building Tippwerk

Requirements: Xcode 26 or newer, [XcodeGen](https://github.com/yonaskolb/XcodeGen), and an Apple
Developer account (a free one works, but its apps expire after 7 days).

```sh
git clone https://github.com/tippwerk/tippwerk-app.git
cd tippwerk-app
cp Config/Local.example.xcconfig Config/Local.xcconfig   # your team ID + bundle ID
scripts/fetch-deps.sh            # AOSP LatinIME + dictionaries, llama.cpp, German extended dictionary, DistilGPT-2
swift test                       # engine tests on macOS
xcodegen generate
open Tippwerk.xcodeproj          # pick your iPhone, Run
```

`Config/Local.xcconfig` is git-ignored. It sets the app's bundle ID (default `com.tippwerk.App`); the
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
  touch points. See [scripts/LM_TRAINING.md](../scripts/LM_TRAINING.md).
- Settings live in an App Group shared by the app and the keyboard. With Full Access, so do the
  learned words; the app restores them through a staging folder the keyboard takes over.
