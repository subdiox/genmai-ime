# genmai

**genmai** (玄米, brown rice) is a Japanese input method for macOS and iOS that combines a classic dictionary-based
conversion engine with an on-device language model. While you type, a small kana-kanji conversion model
(genmai, 310M parameters, running on the Neural Engine with Core ML) converts the whole sentence in the background; its result is shown first in the suggestion window and on the conversion key.
Nothing you type leaves your Mac.

> Status: experimental. It is usable day to day, but expect rough edges.

## Features

- **AI conversion (optional, on device).** The genmai model reads the left context (up to 500 characters of the
  text before the cursor) and the reading and decodes the conversion by beam search. Conversion of each keystroke
  starts immediately (speculative decoding with KV-cache reuse and draft-and-verify), so the result is usually
  ready when you press the conversion key.
- **A complete conversion engine in Swift.** The engine, all rewriters, prediction and learning, the composer,
  key handling, the user dictionary and the data set generators are a faithful Swift port of
  [Mozc](https://github.com/google/mozc) 3.35.6354, verified against the C++ implementation (see *Parity*).
  With AI conversion off, genmai converts exactly like Mozc.
- **Native macOS UI.** InputMethodKit, SwiftUI candidate window, settings, dictionary tool and word registration.

### Accuracy

Reference measurements before the low-latency defaults (300 ms wait, five beams). Strict top-1 accuracy through the IME session layer (`genmai-cli session-eval`, M4 Pro, typing at 120 ms per kana):

| | AJIMEE-Bench (200) | everyday sentences (101) |
|---|---|---|
| engine alone (AI off) | 51.5 % | 72.3 % |
| with AI conversion (genmai 0.1.0) | 94.0 % | 92.1 % |

Conversion-key latency with AI conversion: median 11–19 ms when the key follows the last kana by one typing
interval, 45–64 ms when it is pressed right after it.

## Requirements

- macOS 15 or later, Apple silicon (AI conversion runs on the Neural Engine)
- 0.1–0.3 GB of disk for the AI model
- iOS: iOS 18 or later (a keyboard extension)
- To build: Xcode 26 or later (Swift 6.2 toolchain)

## Install

Download [`Genmai.pkg`](https://github.com/subdiox/genmai-ime/releases/latest/download/Genmai.pkg) from the [latest release](https://github.com/subdiox/genmai-ime/releases/latest) and
open it (the package is signed with a Developer ID and notarized by Apple). It installs for all users (`/Library/Input Methods`, asks for an
administrator) or, with "Install for me only", for your account (`~/Library/Input Methods`, no administrator
needed). **Log out and log back in** afterwards: Genmai then appears in the input menu (or add it in System
Settings › Keyboard › Input Sources). Settings and learning data live in `~/Library/Application Support/Genmai`. To
uninstall, use **Uninstall Genmai…** in the settings (General); it asks which of your data (AI model,
user dictionary, learning data, settings) to remove as well.

### Updates

Genmai checks GitHub for a new release once a day and shows a notification; clicking it opens the update dialog,
which downloads the package (verified against the SHA-256 GitHub lists) and opens the installer. The settings (tab
"Misc" › Updates) turn the automatic check off, check on request and install the update. The check sends no data
besides the request for the release list.

To make a release, bump `kProductVersion` in `Sources/GenmaiBase/VersionDef.swift`, commit, and push the tag
`vX.Y.Z`: the GitHub Actions workflow `Release` builds the package and creates the GitHub release
(`Tools/make_release.sh --publish` does the same from a Mac).

## iOS

The iOS app adds Genmai as a keyboard: 12 keys with toggle input and flicks (kana, letters, numbers) or QWERTY
romaji, a candidate bar, the conversion and suggestion settings and the user dictionary of the macOS version, all
from the same engine, and the same AI conversion (download the model in the app's AI settings).

```sh
brew install xcodegen
Tools/make_ios_project.sh        # iOS/Genmai.xcodeproj from iOS/project.yml (downloads the dictionary)
open iOS/Genmai.xcodeproj        # scheme Genmai; for a device set DEVELOPMENT_TEAM in iOS/Local.xcconfig
```

Then Settings › General › Keyboard › Keyboards › Add New Keyboard… › Genmai, and turn on **Allow Full Access** so
that the keyboard uses the app's settings, user dictionary and AI model and keeps what it learns (nothing is sent
anywhere).

## Build from source

```sh
git clone https://github.com/subdiox/genmai-ime.git
cd genmai-ime
git submodule update --init --depth 1      # Vendor/mozc (Info.plist, icons, credits)
Tools/make_ime_bundle.sh                   # downloads the dictionary, builds build/Genmai.app
build/Genmai.app/Contents/MacOS/GenmaiIME --self_test
```

Install it either with the installer package (`Tools/make_installer_pkg.sh` → `build/Genmai.pkg`, installs into
`/Library/Input Methods` and removes a copy in `~/Library/Input Methods`) or by hand:

```sh
cp -R build/Genmai.app ~/Library/Input\ Methods/
~/Library/Input\ Methods/Genmai.app/Contents/MacOS/GenmaiIME --register_input_source
```

Then log out and log back in, and add **Genmai** in System Settings › Keyboard › Input Sources if it is not in the
input menu.
Settings and learning data live in `~/Library/Application Support/Genmai`.

### AI conversion

In the AI tab, click **Download** (or **Update**). Genmai retrieves the latest compatible model from
[Hugging Face](https://huggingface.co/subdiox/genmai-90M), verifies the checksums and prepares it for the
Neural Engine. You can also run `Tools/prepare_genmai_model.sh`. The previous model selection is ignored.

The decoder passes proper nouns from the active dictionary to each chunk of a `zenzlc-dict1`
prompt. The exact pass after a typing pause uses up to ten beams and the model's self-LM scores. The speculative
pass skips self-LM. Both use the existing dictionary proposals and reading check. For `zenzlc-dict1`, each beam follows the active
system, user and learned dictionary entries or literal kana. The decoder checks draft prefixes too and permits
EOS only after the entire reading is covered. Setting `dictionary_weight` to zero disables these constraints.

Then turn on **Use AI conversion** in the same tab. For fast typing, set **Maximum wait at the conversion key**
to 30 ms and the beam width while typing to 2. These are the defaults for new settings. Existing saved wait
times are preserved. A wait of 0 ms uses only AI results already available at conversion time. If the model
misses the deadline, the dictionary supplies the conversion. Shorter waits can reduce AI coverage.
The beam width affects the last chunk while typing. After a 400 ms pause the converter refines the result
with up to ten beams.

The settings are stored in
`~/Library/Application Support/Genmai/ai_conversion.json`. AI candidates that cannot be read as the input
(e.g. 母は歯痒いらしい for ははははがいたいらしい) are dropped by a check against the dictionary.

## Repository layout

| path | contents |
|---|---|
| `Sources/GenmaiBase`, `GenmaiStorage`, `GenmaiProtocol` | utilities, storage formats, protobuf messages |
| `Sources/GenmaiCore` | conversion engine: dictionary, converter, rewriters, prediction, composer, engine |
| `Sources/GenmaiSession` | key handling and sessions |
| `Sources/GenmaiDataGen`, `genmai-datagen` | builds the data set (`Data/genmai.data`) from the dictionary sources |
| `Sources/GenmaiAI`, `genmai-cli` | the genmai model on Core ML (tokenizer, prompt, decoder) and its CLI |
| `Tools/coreml` | converts a model checkpoint into the Core ML packages the IME runs |
| `Sources/GenmaiClient`, `GenmaiAIClient` | client layer and the AI conversion hook |
| `Sources/GenmaiMac`, `GenmaiRenderer`, `GenmaiGUI`, `GenmaiIME`, `GenmaiApp`, `GenmaiUninstaller` | the macOS app |
| `Sources/GenmaiIOS`, `GenmaiIOSKeyboard`, `GenmaiIOSApp`, `iOS/` | the iOS keyboard (engine client, keyboard UI) and app; the Xcode project |
| `Vendor/mozc` | upstream Mozc (git submodule): dictionary sources and the reference implementation for parity tests |
| `Tools/` | build, bundle, installer and parity scripts |

`PORTING_STATUS.md` lists every upstream C++ file and its state in this port.

## Development

```sh
swift build
swift test                       # ~2,100 tests; model-backed tests are skipped without the AI model
```

### Parity

The C++ Mozc in `Vendor/mozc` is the reference. `Tools/build_oracle.sh` builds its tools with Bazel, and the
fixtures in `Tests/Fixtures/oracle`, `Tests/Fixtures/session` and `Tests/Fixtures/quality_regression` are
compared in the tests: conversion 734/734 inputs (lattice and candidates), prediction 200/200 (desktop and
mobile), 79/79 session scenario files, the 680-case evaluation set, and byte-identical data sets.

### Evaluation

`genmai-cli session-eval [--typing-ms N] [--timeout-ms N] [--draft-beams N] [--errors] <set.json>` types readings through the session layer with and
without AI conversion and reports accuracy and latency (see `CLAUDE.md`).

For single-query timing, run `genmai-cli propose --timing --model <model-dir> --data Data/genmai_optimized.data <set.json>`.
The timer includes conversion and dictionary reranking. Model loading and one warm-up query are excluded.
The CLI emits each top prediction with its latency, then reports exact matches and latency statistics.

To build the optional accelerated Core ML functions, pass `--B 10 --tree-width 64 --sentence-widths 128 192`
to `Tools/coreml/genmai_coreml.py`. The decoder checks the dictionary’s best path against the model and the
current reading lattice. It can return fewer AI alternatives and keep only the two leading contexts between
chunks. Older packages without these functions continue to use the existing decoder.

## License and acknowledgments

- genmai-ime is released under the BSD 3-Clause License (`LICENSE`). The conversion engine, data generators and
  parts of the UI are ported from [Mozc](https://github.com/google/mozc), Copyright Google Inc., BSD 3-Clause.
- The dictionary data built into `genmai.data` contains data derived from IPAdic (NAIST; see `LICENSE`), the
  [Japanese usage dictionary](https://github.com/hiroyuki-komatsu/japanese-usage-dictionary) (BSD 2-Clause)
  and Japan Post zip code data. The data set the input method ships
  ([genmai-dictionary](https://huggingface.co/datasets/subdiox/genmai-dictionary), `genmai_optimized.data`) adds
  proper nouns from Japan Post's zip code data (place names) and
  [SudachiDict](https://github.com/WorksApplications/SudachiDict) (Works Applications, Apache 2.0; it includes UniDic
  and part of NEologd); its notice is in the bundled credits. The AI dictionary scorer also uses attested voiced
  noun readings from SudachiDict. Run `python3 Tools/generate_rendaku.py` after updating the pinned small lexicon.
- The AI models are distributed separately under CC BY-SA 4.0:
  [genmai-310M](https://huggingface.co/subdiox/genmai-310M) is fine-tuned from
  [zenz-v2.5-medium](https://huggingface.co/Miwa-Keita/zenz-v2.5-medium) by Miwa-Keita (CC BY-SA 4.0),
  [genmai-90M](https://huggingface.co/subdiox/genmai-90M) is distilled from genmai-310M into
  [zenz-v3.2-small](https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf) by Miwa-Keita (Apache 2.0).
- Uses [swift-protobuf](https://github.com/apple/swift-protobuf) (Apache 2.0).
- genmai is not affiliated with or endorsed by Google.
