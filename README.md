# Genmai

Genmai (玄米) is a Japanese input method for macOS. It converts kana to kanji on your Mac
using a Swift port of [Mozc](https://github.com/google/mozc). The included dictionary
works offline, with no model download or account required.

Optional **AI conversion** uses the text before the cursor and entries in your dictionary to suggest
a conversion for the whole sentence. For example, こうえん can become 公園 after 近くの or 講演
after 大学での. You can still select another candidate or register your own words.

## Install on macOS

Requires an Apple silicon Mac running macOS 15 or later. Genmai supports English and Japanese.
**Save your work before installing. You need to log out of macOS and log back in to finish setup.**

### Homebrew

Install Genmai for all users with administrator access using the [Genmai tap](https://github.com/subdiox/homebrew-tap).

```sh
brew install --cask subdiox/tap/genmai
```

### Package installer

Download [Genmai.pkg](https://github.com/subdiox/genmai-ime/releases/latest/download/Genmai.pkg)
from the [latest release](https://github.com/subdiox/genmai-ime/releases/latest) and open it.
Choose **Install for me only** or install for all users with administrator access.
Both installation methods use the same Developer ID signed, Apple-notarized package.

### Replacing an earlier build of 2.0.2 or 2.0.3

This release is **2.0.2 (build 5)**. To replace the original 2.0.2 or the withdrawn 2.0.3,
run `brew update` followed by `brew reinstall --cask subdiox/tap/genmai`. For a direct installation,
open the latest **Genmai.pkg** and choose the same destination. You can keep your existing AI model.

### Start typing

Allow Genmai if macOS asks to add an input source. **Log out of macOS and log back in.**
Choose **Hiragana (Genmai)** from the input menu in the menu bar.
If Genmai is missing from the menu, open **System Settings → Keyboard**. Click **Edit…** next to
**Input Sources**, then **+ → Japanese → Genmai → Add**.
Choose which of the five modes appear in the input menu under **Genmai Settings → Input → Input modes**.
Updates preserve the modes you selected.

Select Genmai and open its settings from the input menu to change key bindings, suggestions or conversion behavior.

## Enable AI conversion

AI conversion is off by default. If you installed with Homebrew, run the following command without
`sudo` to download the model for your account and turn on AI conversion after setup.

```sh
genmai model install
```

You can also use **Genmai Settings → AI** with either installation method.

1. Click **Download** to get the Core ML edition of [Genmai 90M v2.1.2](https://huggingface.co/subdiox/genmai-90M/tree/v2.1.2-coreml) from Hugging Face.
   The download is 98.49 MB. Setup expands the model to about 183 MB and can take over a minute.
   If you already have a model and **Update** appears, click it to get the latest compatible version.
2. Wait for setup to finish. **Use AI conversion** turns on automatically after the first download.
   Updating an installed model preserves your choice.

Genmai updates the text as you type. With AI enabled, suggestions appear once the current
conversion is ready. Pressing Space uses that same result and waits if it is still being
computed. Dictionary conversion remains available when the model is unavailable, fails,
or stalls for five seconds.

The new model requires Genmai 2.0 or later. If you used AI conversion in 1.x, Genmai prompts
you to download the new model on first launch after the upgrade. Choose **Not Now** to keep
using dictionary conversion and download the model later in **Settings → AI**.

## Benchmarks

Genmai 2.0.2 with Genmai 90M v2.1.2 INT8 on an Apple M4 Pro running macOS 27.3.
Top-1 accuracy counts exact matches between the first candidate and any accepted answer.

| Benchmark | AI | Top-1 accuracy | Median | P95 | Peak memory |
|:---|:---:|---:|---:|---:|---:|
| [AJIMEE](https://github.com/azooKey/AJIMEE-Bench) · JWTD_v2/v1 | Off | 57.0% (114/200) | 6.27 ms | 23.10 ms | 16.5 MiB |
| AJIMEE | On | **94.5%** (189/200) | 26.34 ms | 105.72 ms | 92.1 MiB |
| [HardBench](https://github.com/fangquinlan/KanaKanji-HardBench) · AFH-400 v3.3 | Off | 29.5% (118/400) | 1.16 ms | 2.67 ms | 12.8 MiB |
| HardBench | On | **83.5%** (334/400) | 25.57 ms | 58.61 ms | 82.4 MiB |

The CLI uses the IME session engine and presses Space immediately after entering each reading.
Times measure the wait from Space to candidates, excluding model setup and UI rendering.
Each row covers one full run. Peak memory covers the CLI process and excludes external
services such as Core ML. No AI requests timed out in these runs. Both datasets were used during development.
See [measurement details](DEVELOPMENT.md#conversion-benchmarks).

## Privacy and learning

Conversion runs locally. Genmai does not send your keystrokes or the surrounding text to a server.
On macOS the packaged input method runs in App Sandbox without network client or server entitlements.
The separate settings app connects to GitHub for app updates and Hugging Face for model updates and downloads.

On Mac, open **Settings → Conversion** to control learning or clear personalization data.
**Settings → Privacy → Secret mode** lets you temporarily disable learning, history-based suggestions and the user dictionary.

## Updates and removal on macOS

| Action | Homebrew | Package installer |
| --- | --- | --- |
| Update | `brew upgrade --cask genmai` | **Settings → Updates** |
| Uninstall | `brew uninstall --cask genmai` | **Settings → General → Uninstall Genmai…** |

**Log out of macOS and log back in after updating or uninstalling.** The input menu and open apps
can keep using the previous version until you do.

For Homebrew installations, the Updates and General panes show the corresponding command and a **Copy**
button. Paste the command into Terminal to run it. Homebrew keeps your settings, user dictionary,
learning data and AI model when you uninstall. The package uninstaller lets you choose which data to remove.

## Development and credits

See the [development guide](DEVELOPMENT.md) for building from source, running tests and evaluating conversion.

Genmai is released under the [BSD 3-Clause License](LICENSE). Its conversion engine, data generators and
parts of the interface are based on [Mozc](https://github.com/google/mozc). Genmai is independent of Google.

The [dictionary](https://huggingface.co/datasets/subdiox/genmai-dictionary) includes data from IPAdic,
the [Japanese usage dictionary](https://github.com/hiroyuki-komatsu/japanese-usage-dictionary), Japan Post
and [SudachiDict](https://github.com/WorksApplications/SudachiDict). See the [third-party notices](DEVELOPMENT.md#third-party-notices)
and bundled credits for details. The [AI model](https://huggingface.co/subdiox/genmai-90M/tree/v2.1.2) is distributed
separately under CC BY-SA 4.0.
