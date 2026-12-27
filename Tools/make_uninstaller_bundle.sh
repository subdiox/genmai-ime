#!/bin/zsh
# Builds the uninstaller app build/UninstallGenmai.app from the SwiftPM product GenmaiUninstaller.
#
# Mirrors the uninstaller_macos rule of mac/BUILD.bazel (bundle UninstallGenmai.app, infoplist
# mac/Uninstaller/Info.plist, icon product_icon.icns). The xib dialogs are a SwiftUI window compiled into the
# executable, so there is no Dialogs.nib and NSMainNibFile is dropped from the Info.plist. Upstream's
# {English,Japanese}.lproj/InfoPlist.strings (which name Mozc) are replaced by Genmai's own {en,ja}.lproj
# names. The bundle is ad-hoc code signed, or with CODESIGN_IDENTITY (Developer ID, hardened runtime, timestamp).
#
# Usage: Tools/make_uninstaller_bundle.sh [--debug]
#   UPSTREAM_SRC=<path to mozc/src>  defaults to Vendor/mozc/src (the git submodule).
#   BUILD_PATH=<dir>             the SwiftPM build directory, defaults to .build-bundle.
#   CODESIGN_IDENTITY=<identity> sign with this identity (e.g. "Developer ID Application") instead of ad hoc.
# Nothing is installed or run; Tools/make_ime_bundle.sh puts the bundle into Genmai.app/Contents/Resources (the
# settings open it from there).
set -euo pipefail

ROOT=${0:A:h:h}
UPSTREAM_SRC=${UPSTREAM_SRC:-$ROOT/Vendor/mozc/src}
CONFIGURATION=release
[[ ${1:-} == --debug ]] && CONFIGURATION=debug
BUILD_PATH=${BUILD_PATH:-$ROOT/.build-bundle}

# Keep in sync with Tools/make_ime_bundle.sh and UninstallerLayout (Sources/GenmaiUninstaller/Uninstaller.swift).
PRODUCT_NAME=Genmai
BUNDLE_ID=io.github.subdiox.genmai.inputmethod.Japanese.Uninstaller
APP_NAME=Uninstall$PRODUCT_NAME
OUT=$ROOT/build/$APP_NAME.app
VERSION=$(sed -n 's/.*kProductVersion = "\(.*\)"/\1/p' "$ROOT/Sources/GenmaiBase/VersionDef.swift")
BUILD_NUMBER=$(sed -n 's/.*kMacBuildNumber = \([0-9]*\)$/\1/p' "$ROOT/Sources/GenmaiBase/VersionDef.swift")
[[ -n "$BUILD_NUMBER" ]] || exit 1

if [[ ! -f $UPSTREAM_SRC/mac/Uninstaller/Info.plist ]]; then
  echo "error: Mozc sources not found at $UPSTREAM_SRC (set UPSTREAM_SRC or run git submodule update --init)" >&2
  exit 1
fi

echo "==> swift build -c $CONFIGURATION (GenmaiUninstaller)"
swift build --arch arm64 --package-path "$ROOT" --build-path "$BUILD_PATH" -c $CONFIGURATION --product GenmaiUninstaller
BIN_DIR=$(swift build --arch arm64 --package-path "$ROOT" --build-path "$BUILD_PATH" -c $CONFIGURATION --show-bin-path)

echo "==> assembling $OUT"
rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources"

sed -e "s|\${PRODUCT_NAME}|$APP_NAME|g" \
    -e "s|\${EXECUTABLE_NAME}|GenmaiUninstaller|g" \
    -e "s|\${PRODUCT_BUNDLE_IDENTIFIER}|$BUNDLE_ID|g" \
    -e "s|\${CURRENT_PROJECT_VERSION}|$BUILD_NUMBER|g" \
    "$UPSTREAM_SRC/mac/Uninstaller/Info.plist" >| "$OUT/Contents/Info.plist"
PLIST=$OUT/Contents/Info.plist
/usr/libexec/PlistBuddy -c "Delete :NSMainNibFile" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleDevelopmentRegion en" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :LSHasLocalizedDisplayName bool true" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :NSHumanReadableCopyright string 'Copyright © 2026 subdiox'" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleName string $APP_NAME" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $VERSION" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :LSMinimumSystemVersion string 15.0" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconName string genmai-uninstaller" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleLocalizations array" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleLocalizations:0 string en" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :CFBundleLocalizations:1 string ja" "$PLIST"
plutil -lint "$PLIST" >/dev/null

cp "$BIN_DIR/GenmaiUninstaller" "$OUT/Contents/MacOS/GenmaiUninstaller"
# The uninstaller icon: 玄 with a trash badge (Assets.car on macOS 26+, the .icns before).
cp "$ROOT/Tools/assets/genmai-uninstaller.icns" "$OUT/Contents/Resources/product_icon.icns"
cp "$ROOT/Tools/assets/genmai-uninstaller.car" "$OUT/Contents/Resources/Assets.car"
# The localized app name (Finder, Dock, menu bar); keep in sync with UninstallerStrings.windowTitle.
write_info_plist_strings() {
  mkdir -p "$OUT/Contents/Resources/$1.lproj"
  printf 'CFBundleName = "%s";\nCFBundleDisplayName = "%s";\n' "$2" "$2" \
    >| "$OUT/Contents/Resources/$1.lproj/InfoPlist.strings"
  plutil -lint "$OUT/Contents/Resources/$1.lproj/InfoPlist.strings" >/dev/null
}
write_info_plist_strings en "Uninstall $PRODUCT_NAME"
write_info_plist_strings ja "${PRODUCT_NAME}のアンインストール"

CODESIGN_IDENTITY=${CODESIGN_IDENTITY:--}
if [[ $CODESIGN_IDENTITY == - ]]; then
  echo "==> codesign (ad hoc)"
  codesign --force --sign - --timestamp=none "$OUT"
else
  # Notarization requires the hardened runtime and a secure timestamp.
  echo "==> codesign ($CODESIGN_IDENTITY)"
  codesign --force --sign "$CODESIGN_IDENTITY" --options runtime --timestamp "$OUT"
fi
codesign --verify --strict "$OUT"

echo "==> done: $OUT"
