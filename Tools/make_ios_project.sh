#!/bin/zsh
# Generates iOS/Genmai.xcodeproj (the iOS app and its keyboard extension) from iOS/project.yml with XcodeGen
# (brew install xcodegen). The app bundles the optimized data set (Data/genmai_optimized.data, downloaded by
# Tools/fetch_dictionary.sh) as build/ios/genmai.data, the name the engine looks for.
set -euo pipefail
cd "${0:A:h}/.."
Tools/fetch_dictionary.sh
mkdir -p build/ios
cp -c Data/genmai_optimized.data build/ios/genmai.data 2>/dev/null || cp Data/genmai_optimized.data build/ios/genmai.data
# Mozc's notices + SudachiDict's (the data set's extra dictionary), as in Tools/make_ime_bundle.sh
awk -v extra=Tools/assets/credits_extended.html \
  '/<\/body><\/html>/ { while ((getline line < extra) > 0) print line } { print }' \
  Vendor/mozc/src/data/installer/credits_en.html >| build/ios/credits_en.html
xcodegen --spec iOS/project.yml
