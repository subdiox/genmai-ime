#!/bin/sh
# Downloads the data set the input method and the iOS app bundle, Data/genmai_optimized.data, from the Hugging Face
# dataset subdiox/genmai-dictionary at a pinned release tag and checks its SHA-256. It is a Mozc data set (same
# format as Data/genmai.data): the OSS dictionary + the extra proper nouns of the extended set (Japan Post place
# names, SudachiDict), optimized for conversion accuracy. Data/genmai.data stays Mozc's own (parity tests).
#
# A new dictionary release: upload the file to the dataset, tag it vX.Y.Z, then update TAG and SHA256 below.
#
# Usage: Tools/fetch_dictionary.sh [--output FILE]   (default: Data/genmai_optimized.data; kept if it matches)
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPOSITORY=subdiox/genmai-dictionary
TAG=v1.0.0
FILE=genmai_optimized.data
SHA256=3e6e2a331755afb248aaa98e1ad60125e84471c32b47bb64c9c99a6c04e1be89
OUT=$ROOT/Data/$FILE
while [ $# -gt 0 ]; do
  case $1 in
    --output) OUT=$2; shift ;;
    *) echo "usage: $0 [--output FILE]" >&2; exit 2 ;;
  esac
  shift
done

if [ -f "$OUT" ] && echo "$SHA256  $OUT" | shasum -a 256 -c - >/dev/null 2>&1; then
  exit 0
fi
echo "==> downloading $REPOSITORY@$TAG/$FILE"
mkdir -p "$(dirname "$OUT")"
curl -sSfL -o "$OUT.tmp" "https://huggingface.co/datasets/$REPOSITORY/resolve/$TAG/$FILE"
if ! echo "$SHA256  $OUT.tmp" | shasum -a 256 -c - >/dev/null; then
  echo "error: checksum mismatch for $FILE" >&2
  rm -f "$OUT.tmp"
  exit 1
fi
mv -f "$OUT.tmp" "$OUT"
