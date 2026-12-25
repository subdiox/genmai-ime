# Genmai

Genmai (玄米) is a Japanese input method for macOS and a keyboard for iOS. It converts kana to kanji
on your device using a Swift port of [Mozc](https://github.com/google/mozc). The included dictionary
works offline, with no model download or account required.

Optional **AI conversion** uses the text before the cursor and entries in your dictionary to suggest
a conversion for the whole sentence. For example, the surrounding text can help Genmai choose between
記者 and 汽車 for きしゃ. You can still select another candidate or register your own words.

## Install on macOS

Requires an Apple silicon Mac running macOS 15 or later.

1. Download [Genmai.pkg](https://github.com/subdiox/genmai-ime/releases/latest/download/Genmai.pkg)
   from the [latest release](https://github.com/subdiox/genmai-ime/releases/latest) and open it.
   The package is signed with Developer ID and notarized by Apple.
2. Choose **Install for me only** or install for all users with administrator access.
3. Allow Genmai if macOS prompts you, then choose **Hiragana (Genmai)** from the input menu in the menu bar.

If Genmai is missing from the menu, open **System Settings → Keyboard**. Click **Edit…** next to
**Input Sources**, then **+ → Japanese → Genmai**. Add one Genmai mode and select it once.
Genmai enables all five modes in the macOS input source list on first use.

Select Genmai and open its settings from the input menu to change key bindings, suggestions or conversion behavior.

## Enable AI conversion

AI conversion is off by default. To try it on Mac, open **Genmai Settings → AI**.

1. Click **Download** to get the [Core ML model](https://huggingface.co/subdiox/genmai-90M) from Hugging Face.
   If you already have a model and **Update** appears, click it to get the latest compatible version.
2. Wait for setup to finish. **Use AI conversion** turns on automatically after the first download.
   Updating an installed model preserves your choice.

Genmai updates the text as you type. With AI enabled, suggestions appear once the current
conversion is ready. Pressing Space uses that same result and waits if it is still being
computed. Dictionary conversion remains available when the model is unavailable, fails,
or stalls for five seconds.

The app and model update separately. If you upgraded from Genmai 1.1, update the model in the AI pane
to use the faster decoder introduced in [1.2](https://github.com/subdiox/genmai-ime/releases/tag/v1.2.0).

## Benchmarks

Genmai 1.2.0 on an Apple M4 Pro. Top-1 accuracy is the share of readings where the first candidate
matched an accepted answer. Both datasets were used during development.

| Benchmark | AI | Top-1 accuracy | Median | P95 | Peak memory |
|:---|:---:|---:|---:|---:|---:|
| [AJIMEE](https://github.com/azooKey/AJIMEE-Bench) · JWTD_v2/v1 | Off | 57.0% (114/200) | 7.64 ms | 35.86 ms | 16.6 MiB |
| AJIMEE | On | **96.0%** (192/200) | 17.71 ms | 92.35 ms | 83.6 MiB |
| [HardBench](https://github.com/fangquinlan/KanaKanji-HardBench) · AFH-400 v3.3 | Off | 29.5% (118/400) | 1.18 ms | 2.83 ms | 12.9 MiB |
| HardBench | On | **76.25%** (305/400) | 13.15 ms | 25.20 ms | 37.2 MiB |

**Timing differs by mode.** AI off measures the time from pressing Space to receiving candidates.
AI on measures a full conversion after warm-up, much of which can run while you type.
The two timings are not directly comparable.

Values are medians of three runs. Peak memory covers the CLI process and excludes external services
such as Core ML. See [measurement details](DEVELOPMENT.md#conversion-benchmarks).

## Privacy and learning

Conversion runs locally. Genmai does not send your keystrokes or the surrounding text to a server.
On macOS the packaged input method runs in App Sandbox without network client or server entitlements.
The separate settings app connects to GitHub for app updates and Hugging Face for model updates and downloads.

On Mac, open **Settings → Conversion** to control learning or clear personalization data.
**Settings → Privacy → Secret mode** lets you temporarily disable learning, history-based suggestions and the user dictionary.

## Updates and removal on macOS

- **Settings → Updates** lets you check for new versions and manage automatic update checks.
- **Settings → General → Uninstall Genmai…** lets you choose which settings, dictionaries, learning data
  and model files to remove.

## iOS keyboard

The iOS app and keyboard extension require iOS 18 or later. [Build and install the app with Xcode](DEVELOPMENT.md#ios),
then go to **Settings → General → Keyboard → Keyboards → Add New Keyboard…** and choose **Genmai**.
Choose a 12-key layout with flick or toggle input, or use QWERTY romaji.

Enable **Allow Full Access** for Genmai to share settings, the user dictionary and the downloaded model
with the keyboard, keep learned conversions and enable haptics. Manage the model in the Genmai app’s AI settings.

## Development and credits

See the [development guide](DEVELOPMENT.md) for building from source, running tests and evaluating conversion.

Genmai is released under the [BSD 3-Clause License](LICENSE). Its conversion engine, data generators and
parts of the interface are based on [Mozc](https://github.com/google/mozc). Genmai is independent of Google.

The [dictionary](https://huggingface.co/datasets/subdiox/genmai-dictionary) includes data from IPAdic,
the [Japanese usage dictionary](https://github.com/hiroyuki-komatsu/japanese-usage-dictionary), Japan Post
and [SudachiDict](https://github.com/WorksApplications/SudachiDict). See the [third-party notices](DEVELOPMENT.md#third-party-notices)
and bundled credits for details. The [AI model](https://huggingface.co/subdiox/genmai-90M) is distributed
separately under CC BY-SA 4.0.
