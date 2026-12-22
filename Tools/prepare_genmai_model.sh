#!/bin/zsh
# Usage: Tools/prepare_genmai_model.sh [destination dir]
set -euo pipefail

ROOT=${0:A:h:h}
BUILD_PATH=${BUILD_PATH:-$ROOT/.build-genmai}

echo "==> swift build genmai-cli ($BUILD_PATH)"
swift build --package-path "$ROOT" --build-path "$BUILD_PATH" -c release --product genmai-cli
"$BUILD_PATH/release/genmai-cli" install "$@"
