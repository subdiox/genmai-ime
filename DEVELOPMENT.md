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
For a new v2 run, supply one dataset per process. Use a JSON array with a hiragana `query`, an `answer` array of accepted
strings and optional `left_context`. Preserve each benchmark’s accepted variants and context. Omit the
unscored HardBench example.

```sh
swift build -c release --product genmai-cli
export GENMAI_DATA_FILE="$PWD/Data/genmai_optimized.data"
export GENMAI_MODEL_DIR="/path/to/prepared/model"
CLI=.build/release/genmai-cli
/usr/bin/time -l "$CLI" session-eval --plain-only --out-dir build/plain set.json
/usr/bin/time -l "$CLI" eval --tag v2 --out-dir build set.json
"$CLI" session-eval --settle idle --out-dir build/session set.json
```

- `session-eval --plain-only` uses a temporary profile and skips model loading. It measures the Space key
  after typing the reading. This CLI option was added after the 1.2.0 app release.
- `eval` reports full dictionary search and ranking time per query, excluding initial model loading.
  `session-eval --settle idle` also exercises the IME candidate merging and waits for speculative conversion
  before pressing Space. For historical measurements, see the instructions at the corresponding app revision.
- Run each dataset and mode three times sequentially. Take the median per metric. Divide the peak memory
  footprint in bytes by 1,048,576 for MiB.

## Dictionary and model changes

The [Genmai 2.0 model](https://huggingface.co/subdiox/genmai-90M/tree/v2.0.0-coreml) scores up to
32 dictionary candidates with a character BERT and re-evaluates six finalists. The input window holds
24 left-context scalars, 18 surface scalars and 19 reading scalars plus three special tokens.
Long readings are split using dictionary word boundaries and punctuation. Each winning chunk becomes
left context for the next.

To reproduce the Core ML export on macOS, use Python 3.12 and a local copy of the v2 checkpoint.

```sh
python -m pip install -r Tools/coreml/requirements.txt
python Tools/coreml/genmai_coreml.py /path/to/checkpoint build/export
xcrun coremlcompiler compile build/export/genmai.mlpackage build/export
GENMAI_MODEL_DIR="$PWD/build/export" swift test --filter GenmaiAI
```

Publish `model-bert-coreml.zip` alongside the checkpoint's `config.json`, `vocab.txt` and
`relwords.json` under a separate `v2.Y.Z-coreml` tag. Keep the original Python tag intact.
The archive contains one multifunction package, its ranker configuration and the memory-mapped
lexical table. The app checks the file hashes and architecture, compiles the package and opens
all three functions before installing it. Use `Tools/prepare_genmai_model.sh` to install the latest
compatible model or pass a test directory to keep the user profile untouched.
For the sandboxed macOS bundle self-test, `GENMAI_MODEL_DIR` must point inside
`~/Library/Application Support/Genmai/`. The standalone CLI can load a model from any readable directory.

## Releases

Update `kProductVersion` in [VersionDef.swift](Sources/GenmaiBase/VersionDef.swift) and the marketing
version in [project.yml](iOS/project.yml). Commit and push, then publish a GitHub release tagged
`vX.Y.Z` at that commit. Alternatively, use `Tools/make_release.sh --publish --notes <file>`.
Publishing triggers the [release workflow](.github/workflows/release.yml), which calls the
[CI job](.github/workflows/ci.yml). Once all checks pass, the same runner signs, notarizes and
attaches `Genmai.pkg`. Pushes, pull requests and manual CI runs only run checks. Check the asset before announcing availability. Compatible model tags are
published separately on Hugging Face.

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
- The separately distributed [Genmai model](https://huggingface.co/subdiox/genmai-90M/tree/v2.0.0-coreml) is licensed under
  CC BY-SA 4.0. Its base model is [Japanese character BERT](https://huggingface.co/tohoku-nlp/bert-base-japanese-char-v3)
  by Tohoku University (Apache 2.0). See the model card for training history and attribution.
- [SwiftProtobuf](https://github.com/apple/swift-protobuf) is licensed under Apache 2.0.
