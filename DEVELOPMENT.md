# Developing Genmai

Use Xcode 26 or later with Swift 6.2. Both platforms use the Mozc submodule for resources and credits.

```sh
git clone https://github.com/subdiox/genmai-ime.git
cd genmai-ime
git submodule update --init --depth 1
```

## macOS

Run `Tools/make_ime_bundle.sh` to download the pinned dictionary, build `build/Genmai.app` and run its
conversion self-test. Run `Tools/make_installer_pkg.sh` for a local `build/Genmai.pkg`. The local package
is unsigned by default. The macOS package targets arm64 only. See the [installation instructions](README.md#install-on-macos).

The package requests logout through Installer’s `RequireLogout`. It registers the input source once
as the console user without switching keyboards or restarting macOS services. A fresh graphical install
schedules the welcome window for the next IME launch. Run `Tools/installer/test_postinstall.sh`
to test install paths without changing macOS settings.

Increment `kMacBuildNumber` in `VersionDef.swift` for each macOS distribution, even a rebuild of the
same `kProductVersion`. The three macOS bundles use that number for `CFBundleVersion`. The cask also
includes it in the download URL to avoid reusing a cached installer.

### Homebrew

The package build renders [the Genmai cask](Tools/homebrew/genmai.rb.in) to `build/homebrew/Casks/genmai.rb`.
Run `brew ruby Tools/homebrew/test_cask.rb` to check the system package and CLI without installing anything.
The cask points to the GitHub release. Only the cask generated from the final notarized package has the
correct checksum for distribution.

`brew install --cask subdiox/tap/genmai` installs Genmai for all users in
`/Library/Input Methods` through the command-line installer. This requires administrator access.
For a per-user installation, open `Genmai.pkg` directly and select **Install for me only**.

Homebrew and the CLI use English. After the logout reminder, Homebrew prints the optional `genmai model install` command. Each user runs it without `sudo` to download
the model and enable AI conversion once Core ML is ready.
The settings helper checks the system bundle path and the Genmai Caskroom receipt to show the update
and removal commands. Keep the cask token `genmai` in sync with that check.

## iOS

```sh
brew install xcodegen
Tools/make_ios_project.sh
open iOS/Genmai.xcodeproj
```

Run the Genmai scheme. For a physical device, set `DEVELOPMENT_TEAM` in `iOS/Local.xcconfig` and register
the app group for your team. See [Signing.xcconfig](iOS/Signing.xcconfig). Edit [project.yml](iOS/project.yml)
and regenerate the project to change build settings.

## Tests

```sh
Tools/build_data.sh
Tools/fetch_dictionary.sh
swift build
swift test
```

Set `GENMAI_MODEL_DIR` to a prepared model directory for tests that require Core ML. Tests that require
a missing model are skipped. [PORTING_STATUS.md](PORTING_STATUS.md) tracks the Mozc port.
`Tools/build_oracle.sh` builds upstream tools for generating reference fixtures.

## Conversion benchmarks

The [README benchmarks](README.md#benchmarks) use
[AJIMEE JWTD_v2/v1](https://github.com/azooKey/AJIMEE-Bench/tree/401666cd56d1a570c2021798b64b6da4396bfd45)
and [HardBench AFH-400 v3.3](https://github.com/fangquinlan/KanaKanji-HardBench/tree/96882e6c387896dd483a357708d6e779126ad0f1).
Use one dataset and one mode per process. Supply a JSON array with a hiragana `query`, an `answer`
array of accepted strings and optional `left_context`. Preserve the original order, context and
accepted variants. Omit the unscored HardBench example.

```sh
swift build -c release -Xswiftc -enable-testing --product genmai-cli
export GENMAI_DATA_FILE="$PWD/Data/genmai_optimized.data"
export GENMAI_MODEL_DIR="/path/to/installed/model"
for mode in plain ai; do
  for set in afh.json ajimee.json; do
    .build/release/genmai-cli session-eval "--$mode-only" \
      --out-dir "build/results/$mode" "$set"
  done
done
```

Use exact top-1 matches from the session's `strict` counter. This includes the IME's reading check,
candidate merging and fallback. The runner creates a temporary profile and sends the kana keys
back to back followed immediately by Space. The latency includes waiting for unfinished speculation
up to the normal five-second limit. Startup and typing time are excluded. Use the Space median, P95 and
peak physical footprint in MiB printed by the CLI for each full run. The measurements exclude the macOS input
controller, candidate window and external Core ML services.

For automatic suggestions, run `session-eval --ai-only --suggestion-timing --prepare-prefix`.
This waits for the penultimate kana's inference before timing the final key. The `total` field includes the session
refresh after inference. Exclude missing suggestions (`—`) from latency statistics and report
their count separately. To include competition with ongoing inference, replace
`--prepare-prefix` with `--typing-ms 85`. Neither measurement includes window rendering.

## Dictionary and model changes

Genmai 2.0 uses [Genmai 90M v2.1.2](https://huggingface.co/subdiox/genmai-90M/tree/v2.1.2).
The reader ranks short contextual candidates. The decoder generates dictionary-constrained
alternatives and rescores whole sentences. The IME supplies live system, user and learned entries.
Model-backed features run on the device.

Build the Swift exporter on macOS and point it at the complete v2.1.2 checkpoint, including
`sha256.json`. Choose a new export directory. The local installer exercises the same package
verification, compilation, preparation and replacement path used by Settings, with locally
computed download hashes and an isolated cache.

```sh
swift build -c release --product genmai-coreml
tool=.build/release/genmai-coreml
"$tool" export /path/to/v2.1.2 build/export
"$tool" install build/export build/installed
"$tool" convert build/installed Data/genmai_optimized.data こうえん 舞台
GENMAI_MODEL_DIR="$PWD/build/installed" GENMAI_COMPACT_CHECKPOINT=/path/to/v2.1.2 \
  swift test -c release -Xswiftc -enable-testing
```

Publish `config.json` and `genmai-2.1.2-coreml-int8.zip` under the model repository tag
`v2.1.2-coreml`, with attribution and license notices. Keep the checkpoint tag separate.
The installer checks file hashes, validates the model configuration and lexical resources,
and opens the reader and decoder functions before enabling the model. Use
`Tools/prepare_genmai_model.sh /path/to/test-directory` to test the published download.

The v2.1.2 download contains the original shared compressed parameters once, plus the two Core ML
graphs. On installation, Swift verifies their hashes, reconstructs the INT8 blobs, compiles the
packages and discards the archive after success. Do not upload the expanded development packages.
The download size differs from installed size and runtime memory. On macOS the settings app invokes
the bundled input method with `--prepare_model` at the final model path so Core ML can populate the
same executable's cache. A failed preparation restores the previous files.

The weight-free ML Program templates in `Tools/coreml/Graphs` come from the original Genmai
Core ML exports (CC BY-SA 4.0). Their blob offsets are fixed. The exporter verifies the
checkpoint before decoding the Swift100 bank and writing the corresponding weight blobs.
A new architecture needs matching graphs and weight layouts. The optional checkpoint test
checks the 100 MB archive limit, extracts the ZIP, compares both restored weight files byte for byte with the local export and verifies their reference SHA-256 hashes.

For model-only diagnostics use `genmai-coreml eval MODEL DATA INPUT OUTPUT`.
HardBench expects `answer_key.jsonl` beside `questions.jsonl`. The standalone command skips
the session and its post-processing.

## Releases

Update `kProductVersion` in [VersionDef.swift](Sources/GenmaiBase/VersionDef.swift) and the marketing
version in [project.yml](iOS/project.yml). Commit and push, then publish a GitHub release tagged
`vX.Y.Z` at that commit. Alternatively, use `Tools/make_release.sh --publish --notes <file>`.
Publishing triggers the [release workflow](.github/workflows/release.yml), which calls the
[CI job](.github/workflows/ci.yml). Once all checks pass, the same runner signs, notarizes and
attaches `Genmai.pkg`. Publishing a draft that already contains the notarized `Genmai.pkg` skips the
second build to preserve its checksum. Pushes, pull requests and manual CI runs only run checks.
Verify the public asset against the generated cask before updating [the tap](https://github.com/subdiox/homebrew-tap).
Compatible model tags are published separately on Hugging Face.

## Third-party notices

- genmai-ime is released under the BSD 3-Clause License (`LICENSE`). The conversion engine, data generators and
  parts of the UI are ported from [Mozc](https://github.com/google/mozc), Copyright Google Inc., BSD 3-Clause.
- The dictionary data built into `genmai.data` contains data derived from IPAdic (NAIST; see `LICENSE`), the
  [Japanese usage dictionary](https://github.com/hiroyuki-komatsu/japanese-usage-dictionary) (BSD 2-Clause)
  and Japan Post zip code data. The data set the input method ships
  ([genmai-dictionary](https://huggingface.co/datasets/subdiox/genmai-dictionary), `genmai_optimized.data`) adds
  proper nouns from Japan Post's zip code data (place names) and
  [SudachiDict](https://github.com/WorksApplications/SudachiDict) (Works Applications, Apache 2.0; it includes UniDic
  and part of NEologd); its notice is in the bundled credits.
- The separately distributed [Genmai model](https://huggingface.co/subdiox/genmai-90M/tree/v2.1.2) is licensed under
  CC BY-SA 4.0. Its base model is [Japanese character BERT](https://huggingface.co/tohoku-nlp/bert-base-japanese-char-v3)
  by Tohoku University (Apache 2.0). See the model card for training history and attribution.
- [SwiftProtobuf](https://github.com/apple/swift-protobuf) is licensed under Apache 2.0.
