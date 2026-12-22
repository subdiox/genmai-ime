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
is unsigned by default. See the [installation instructions](README.md#install-on-macos).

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

The [README measurements](README.md#benchmarks) use
[AJIMEE JWTD_v2/v1](https://github.com/azooKey/AJIMEE-Bench/tree/401666cd56d1a570c2021798b64b6da4396bfd45)
and [HardBench AFH-400 v3.3](https://github.com/fangquinlan/KanaKanji-HardBench/tree/96882e6c387896dd483a357708d6e779126ad0f1).
Supply one dataset per process. Use a JSON array with a hiragana `query`, an `answer` array of accepted
strings and optional `left_context`. Preserve each benchmark’s accepted variants and context. Omit the
unscored HardBench example.

```sh
swift build -c release --product genmai-cli
export GENMAI_DATA_FILE="$PWD/Data/genmai_optimized.data"
export GENMAI_MODEL_DIR="/path/to/prepared/model"
CLI=.build/release/genmai-cli
/usr/bin/time -l "$CLI" session-eval --plain-only --out-dir build/plain set.json
/usr/bin/time -l "$CLI" propose --timing --model "$GENMAI_MODEL_DIR" --data "$GENMAI_DATA_FILE" set.json
"$CLI" session-eval --settle idle --out-dir build/session set.json
```

- `session-eval --plain-only` uses a temporary profile and skips model loading. It measures the Space key
  after typing the reading. This CLI option was added after the 1.2.0 app release.
- `propose --timing` times conversion and dictionary reranking together, excluding startup and one warm-up
  query. It emits each top prediction and its latency. The session check waits for background results and
  confirms the same aggregate top-1 counts. Individual outputs can differ.
- The comparison uses [Mitsume](https://github.com/sizumita/mitsume-engine/tree/9bbdb409ac4749560595121e464d598c6d1320fd)
  with [medium FP16](https://huggingface.co/sizumita/mitsume-v1-medium/tree/cc9e682c9341b6f1987a8ce751d1466d79583987).
  Run `mitsume-ggml-eval --resources <dir> --ajimee <items> --device cpu --threads 4 --quant f16 --pool 5`.
  Use its second-pass `ms_warm` summary. The runtime reported SME2 BF16 for the language models.
- Run each combination three times sequentially. Take the median per metric. Divide the peak memory
  footprint in bytes by 1,048,576 for MiB. The CLIs have different warm-up, candidate and timing policies.

## Dictionary and model changes

After updating the pinned Sudachi small lexicon, run `python3 Tools/generate_rendaku.py` and review
the generated [compound readings](Sources/GenmaiClient/AIConversion/Rendaku.swift).

To include the accelerated decoder, pass `--B 10 --tree-width 64 --sentence-widths 128 192` to
[genmai_coreml.py](Tools/coreml/genmai_coreml.py). Genmai checks the dictionary’s proposed conversion
against the model and reading lattice. This path can return fewer AI alternatives and retain only the
two leading contexts between chunks. Older packages continue to use the previous decoder.

## Releases

Update `kProductVersion` in [VersionDef.swift](Sources/GenmaiBase/VersionDef.swift) and the marketing
version in [project.yml](iOS/project.yml). Commit and push, then publish a GitHub release tagged
`vX.Y.Z` at that commit. Alternatively, use `Tools/make_release.sh --publish --notes <file>`.
Publishing triggers the [release workflow](.github/workflows/release.yml), which signs, notarizes and
attaches `Genmai.pkg`. Check the asset before announcing availability. Compatible model tags are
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
  and part of NEologd); its notice is in the bundled credits. The AI dictionary scorer also uses attested voiced
  noun readings from SudachiDict.
- The separately distributed [Genmai model](https://huggingface.co/subdiox/genmai-90M) is licensed under
  CC BY-SA 4.0. Its base model is [zenz-v3.2-small](https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf)
  by Miwa-Keita (Apache 2.0). See the model card for training history and attribution.
- [SwiftProtobuf](https://github.com/apple/swift-protobuf) is licensed under Apache 2.0.
