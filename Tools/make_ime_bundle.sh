#!/bin/zsh
# Builds the macOS input method bundle build/Genmai.app from the SwiftPM products GenmaiIME and GenmaiApp.
#
# Layout (mirrors the C++ Mozc.app built by mac/BUILD.bazel, minus the separate server/renderer processes,
# which run in-process in the Swift port):
#   Genmai.app/Contents/Info.plist                 <- mac/Info.plist with the ${...} variables substituted
#   Genmai.app/Contents/MacOS/GenmaiIME              <- IMKServer + GenmaiImkInputController + candidate window
#                                                   (+ AI conversion hook, Core ML). The genmai model is not
#                                                   bundled: the settings (tab "AI") download it to
#                                                   ~/Library/Application Support/Genmai/model.
#   Genmai.app/Contents/Resources/*.tiff, *.icns   <- data/images/mac (input mode icons, product icon, logo)
#   Genmai.app/Contents/Resources/{English,Japanese}.lproj/InfoPlist.strings
#   Genmai.app/Contents/Resources/credits_en.html  <- data/installer/credits_en.html (+ Tools/assets/
#                                                   credits_extended.html for the optimized / extended sets)
#   Genmai.app/Contents/Resources/genmai.data        <- Data/genmai_optimized.data (the optimized data set,
#                                                   downloaded by Tools/fetch_dictionary.sh from Hugging Face);
#                                                   OssDataManager finds it via Bundle.main (the Genmai app finds
#                                                   it next to itself)
#   Genmai.app/Contents/Resources/Genmai.app       <- GenmaiApp (config dialog, dictionary tool, word register,
#                                                   about, error, update), named after the product so that the
#                                                   Dock, the app switcher and Activity Monitor show "Genmai"
#   Genmai.app/Contents/Resources/UninstallGenmai.app <- Tools/make_uninstaller_bundle.sh, opened from the
#                                                   settings (General › Uninstall Genmai…); nothing is put in
#                                                   /Applications
# All bundles are ad-hoc code signed, or with CODESIGN_IDENTITY (a "Developer ID Application" identity, with the
# hardened runtime and a secure timestamp, as notarization requires; Tools/make_installer_pkg.sh --release).
#
# Usage: Tools/make_ime_bundle.sh [--debug]
#   UPSTREAM_SRC=<path to mozc/src>  defaults to Vendor/mozc/src (the git submodule).
#   DATA_SET=<path>             the data set to bundle, defaults to Data/genmai_optimized.data (fetched with
#                                Tools/fetch_dictionary.sh when missing or outdated); e.g. Data/genmai_extended.data
#                                (Tools/build_data.sh --oss --extended) or Data/genmai.data (Mozc's own) to compare.
#   BUILD_PATH=<dir>             the SwiftPM build directory, defaults to .build-bundle.
#   CODESIGN_IDENTITY=<identity> sign every bundle with this identity instead of ad hoc (also passed to
#                                Tools/make_uninstaller_bundle.sh).
# After assembling, `GenmaiIME --self_test` is run from the bundle (loads the bundled data set, converts a few
# sentences with a temporary user profile, with AI conversion off and, if the model is installed, on; nothing is
# registered or installed).
#
# Installing (manual; this script never installs anything):
#   cp -R build/Genmai.app ~/Library/Input\ Methods/
#   then log out and in (or run `~/Library/Input\ Methods/Genmai.app/Contents/MacOS/GenmaiIME --register_input_source`)
#   and add "Genmai" in System Settings > Keyboard > Input Sources.
set -euo pipefail

ROOT=${0:A:h:h}
UPSTREAM_SRC=${UPSTREAM_SRC:-$ROOT/Vendor/mozc/src}
CONFIGURATION=release
for arg in "$@"; do
  case $arg in
    --debug) CONFIGURATION=debug ;;
  esac
done
BUILD_PATH=${BUILD_PATH:-$ROOT/.build-bundle}
OUT=$ROOT/build/Genmai.app

# Bundle identity. Different from the C++ OSS build (org.mozc.inputmethod.Japanese) so both can coexist.
# Input method bundle identifiers must contain ".inputmethod.".
BUNDLE_ID=io.github.subdiox.genmai.inputmethod.Japanese
PRODUCT_NAME=Genmai
DISPLAY_NAME_EN="Genmai"
DISPLAY_NAME_JA="Genmai"
INPUT_MODE_ANNOTATION="Genmai"
VERSION=$(sed -n 's/.*kProductVersion = "\(.*\)"/\1/p' "$ROOT/Sources/GenmaiBase/VersionDef.swift")
SHORT_VERSION=$VERSION
COPYRIGHT="Copyright © 2026 subdiox"

if [[ -z ${DATA_SET:-} ]]; then
  DATA_SET=$ROOT/Data/genmai_optimized.data
  "$ROOT/Tools/fetch_dictionary.sh" --output "$DATA_SET"
fi
if [[ ! -f $DATA_SET ]]; then
  echo "error: data set not found at $DATA_SET (run Tools/build_data.sh or unset DATA_SET)" >&2
  exit 1
fi

if [[ ! -f $UPSTREAM_SRC/mac/Info.plist ]]; then
  echo "error: Mozc sources not found at $UPSTREAM_SRC (set UPSTREAM_SRC or run git submodule update --init)" >&2
  exit 1
fi

echo "==> swift build -c $CONFIGURATION (GenmaiIME, GenmaiApp)"
swift build --arch arm64 --package-path "$ROOT" --build-path "$BUILD_PATH" -c $CONFIGURATION --product GenmaiIME
swift build --arch arm64 --package-path "$ROOT" --build-path "$BUILD_PATH" -c $CONFIGURATION --product GenmaiInputSourceTool
# Swift Build can record the deployment target as the SDK in LC_BUILD_VERSION.
# Link the settings app with the actual SDK version for native window chrome.
SDK_VERSION=$(xcrun --sdk macosx --show-sdk-version)
swift build --arch arm64 --package-path "$ROOT" --build-path "$BUILD_PATH" -c $CONFIGURATION --product GenmaiApp \
  -Xlinker -platform_version -Xlinker macos -Xlinker 15.0 -Xlinker "$SDK_VERSION"
BIN_DIR=$(swift build --arch arm64 --package-path "$ROOT" --build-path "$BUILD_PATH" -c $CONFIGURATION --show-bin-path)

echo "==> assembling $OUT"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources" "$OUT/Contents/Helpers"
cp "$BIN_DIR/GenmaiInputSourceTool" "$OUT/Contents/Helpers/"

substitute() {
  sed -e "s|\${PRODUCT_NAME}|$PRODUCT_NAME|g" \
      -e "s|\${EXECUTABLE_NAME}|$2|g" \
      -e "s|\${PRODUCT_BUNDLE_IDENTIFIER}|$3|g" \
      -e "s|\${CURRENT_PROJECT_VERSION}|$VERSION|g" \
      -e "s|\${MARKETING_VERSION}|$SHORT_VERSION|g" \
      -e "s|\${GOOGLE_VERSIONINFO_FINDER}|$DISPLAY_NAME_EN $VERSION|g" \
      -e "s|\${GOOGLE_VERSIONINFO_ABOUT}|$COPYRIGHT|g" \
      -e "s|\${CF_BUNDLE_NAME_EN}|$DISPLAY_NAME_EN|g" \
      -e "s|\${CF_BUNDLE_NAME_JA}|$DISPLAY_NAME_JA|g" \
      -e "s|\${NS_HUMAN_READABLE_COPYRIGHT}|$COPYRIGHT|g" \
      -e "s|\${INPUT_MODE_ANNOTATION}|$INPUT_MODE_ANNOTATION|g" \
      "$1"
}

# --- Genmai.app (the input method) ---
substitute "$UPSTREAM_SRC/mac/Info.plist" GenmaiIME "$BUNDLE_ID" \
  | sed -e "s|MozcImkInputController|GenmaiImkInputController|g" >| "$OUT/Contents/Info.plist"
# Group the five visible IMK modes under Genmai in the System Settings add/remove UI.
# Keep every child ID and its menu icon, keyboard shortcuts and visibility intact.
/usr/libexec/PlistBuddy -c "Add :ComponentInputModeDict:TISUnifiedUIForInputMethodEnabling bool true" "$OUT/Contents/Info.plist"
# The display name shown in the input menu.
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $DISPLAY_NAME_EN" "$OUT/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName $DISPLAY_NAME_EN" "$OUT/Contents/Info.plist"
# The icon: Assets.car (Icon Composer, macOS 26+: the system draws the shape and the glass) with the .icns as the
# fallback for macOS 15 (Tools/make_icon.swift makes both).
/usr/libexec/PlistBuddy -c "Add :CFBundleIconName string genmai" "$OUT/Contents/Info.plist"
plutil -lint "$OUT/Contents/Info.plist" >/dev/null
cp "$BIN_DIR/GenmaiIME" "$OUT/Contents/MacOS/GenmaiIME"
cp "$DATA_SET" "$OUT/Contents/Resources/genmai.data"

for image in "$UPSTREAM_SRC"/data/images/mac/*.tiff; do
  cp "$image" "$OUT/Contents/Resources/"
done
cp "$ROOT/Tools/assets/genmai.icns" "$OUT/Contents/Resources/product_icon.icns"
cp "$ROOT/Tools/assets/genmai.car" "$OUT/Contents/Resources/Assets.car"
cp "$ROOT/Tools/assets/product_logo.png" "$OUT/Contents/Resources/product_logo.png"
if [[ -f $UPSTREAM_SRC/data/installer/credits_en.html ]]; then
  if [[ ${DATA_SET:t} == genmai.data ]]; then
    cp "$UPSTREAM_SRC/data/installer/credits_en.html" "$OUT/Contents/Resources/"
  else
    # the optimized / extended data set's extra dictionary: SudachiDict's notice before </body>
    awk -v extra="$ROOT/Tools/assets/credits_extended.html" \
      '/<\/body><\/html>/ { while ((getline line < extra) > 0) print line } { print }' \
      "$UPSTREAM_SRC/data/installer/credits_en.html" >| "$OUT/Contents/Resources/credits_en.html"
  fi
fi
for lproj in English Japanese; do
  mkdir -p "$OUT/Contents/Resources/$lproj.lproj"
  # Convert to UTF-8 if the file is UTF-16 (CFBundle accepts both).
  if file "$UPSTREAM_SRC/mac/$lproj.lproj/InfoPlist.strings" | grep -q "UTF-16"; then
    iconv -f UTF-16 -t UTF-8 "$UPSTREAM_SRC/mac/$lproj.lproj/InfoPlist.strings" >| "$OUT/strings.tmp"
  else
    cp "$UPSTREAM_SRC/mac/$lproj.lproj/InfoPlist.strings" "$OUT/strings.tmp"
  fi
  substitute "$OUT/strings.tmp" GenmaiIME "$BUNDLE_ID" >| "$OUT/Contents/Resources/$lproj.lproj/InfoPlist.strings"
  rm "$OUT/strings.tmp"
  plutil -lint "$OUT/Contents/Resources/$lproj.lproj/InfoPlist.strings" >/dev/null
done

# --- Genmai.app in Contents/Resources (GenmaiApp, the dialogs) ---
TOOL=$OUT/Contents/Resources/$PRODUCT_NAME.app
mkdir -p "$TOOL/Contents/MacOS" "$TOOL/Contents/Resources"
cp "$BIN_DIR/GenmaiApp" "$TOOL/Contents/MacOS/$PRODUCT_NAME"
# The settings icon: 玄 with a gear badge.
cp "$ROOT/Tools/assets/genmai-settings.icns" "$TOOL/Contents/Resources/product_icon.icns"
cp "$ROOT/Tools/assets/genmai-settings.car" "$TOOL/Contents/Resources/Assets.car"
cp "$ROOT/Tools/assets/product_logo.png" "$TOOL/Contents/Resources/product_logo.png"
cat >| "$TOOL/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>Japanese</string>
	<key>CFBundleLocalizations</key>
	<array>
		<string>en</string>
		<string>ja</string>
	</array>
	<key>CFBundleExecutable</key>
	<string>$PRODUCT_NAME</string>
	<key>CFBundleIconFile</key>
	<string>product_icon.icns</string>
	<key>CFBundleIconName</key>
	<string>genmai-settings</string>
	<key>CFBundleIdentifier</key>
	<string>$BUNDLE_ID.Tool</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$DISPLAY_NAME_EN</string>
	<key>CFBundleDisplayName</key>
	<string>$DISPLAY_NAME_EN</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleVersion</key>
	<string>$VERSION</string>
	<key>CFBundleShortVersionString</key>
	<string>$SHORT_VERSION</string>
	<key>NSHumanReadableCopyright</key>
	<string>$COPYRIGHT</string>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>LSMinimumSystemVersion</key>
	<string>15.0</string>
</dict>
</plist>
PLIST
plutil -lint "$TOOL/Contents/Info.plist" >/dev/null

echo "==> UninstallGenmai.app (Tools/make_uninstaller_bundle.sh)"
BUILD_PATH=$BUILD_PATH CODESIGN_IDENTITY=${CODESIGN_IDENTITY:--} "$ROOT/Tools/make_uninstaller_bundle.sh" ${${CONFIGURATION:#release}:+--debug}
ditto "$ROOT/build/UninstallGenmai.app" "$OUT/Contents/Resources/UninstallGenmai.app"

# Inside out: the uninstaller was signed by its script, then the dialogs app, then the input method.
CODESIGN_IDENTITY=${CODESIGN_IDENTITY:--}
if [[ $CODESIGN_IDENTITY == - ]]; then
  echo "==> codesign (ad hoc)"
  CODESIGN_FLAGS=(--sign - --timestamp=none)
else
  echo "==> codesign ($CODESIGN_IDENTITY)"
  CODESIGN_FLAGS=(--sign "$CODESIGN_IDENTITY" --options runtime --timestamp)
fi
codesign --force $CODESIGN_FLAGS --identifier "$BUNDLE_ID.InputSourceTool" "$OUT/Contents/Helpers/GenmaiInputSourceTool"
codesign --force $CODESIGN_FLAGS "$TOOL"
codesign --force $CODESIGN_FLAGS --entitlements "$ROOT/Tools/GenmaiIME.entitlements" "$OUT"
codesign --verify --strict --deep "$OUT"

echo "==> self test (bundled data set)"
"$OUT/Contents/MacOS/GenmaiIME" --verify_network_sandbox
GENMAI_DATA_FILE= "$OUT/Contents/MacOS/GenmaiIME" --self_test

echo "==> done: $OUT"
echo "Install manually: cp -R \"$OUT\" ~/Library/Input\\ Methods/ && log out and in."
