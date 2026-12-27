#!/bin/sh
# Exercise the rendered scripts without registering an IME or changing macOS.
set -eu
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export work COMMAND_LINE_INSTALL=1
script=$work/postinstall
source=${1:-$(dirname "$0")/postflight_template.sh}
if grep -Eq 'killall|kickstart|GenmaiInputSourceTool|--verify_input_sources|/usr/bin/open|osascript' "$source"; then
  echo "Unexpected operation before logout" >&2
  exit 1
fi
sed -e 's|^APP=.*|APP="$work/Genmai.app"|' \
    -e 's|@@@GENMAI_APP_NAME@@@|Genmai.app|g' \
    -e 's|/usr/bin/id |mock_id |g' -e 's|/usr/bin/stat |mock_stat |g' \
    -e 's|/usr/bin/dscl |mock_dscl |g' -e 's|/bin/launchctl |mock_launchctl |g' \
    -e 's|/bin/rm |mock_rm |g' "$source" > "$work/body"
cat > "$script" <<'MOCK'
mock_id() { if [ "$#" = 1 ]; then echo "$installer"; else echo 501; fi; }
mock_stat() { echo "$console"; }
mock_dscl() { echo "NFSHomeDirectory: $work/test home"; }
mock_rm() {
  [ "$actor" = 501 ] && [ "$1" = -rf ] && [ "$2" = "$work/test home/Library/Input Methods/Genmai.app" ] || exit 98
  echo "501 remove shadow" >> "$work/actual"
}
mock_launchctl() {
  [ "$1 $2 $3 $4 $5 $6" = "asuser 501 /usr/bin/sudo -H -u tester" ] || exit 99
  shift 6
  actor=501 "$@"
}
export actor=$installer
MOCK
cat "$work/body" >> "$script"
app="$work/Genmai.app/Contents"
mkdir -p "$app/MacOS"
cat > "$app/MacOS/GenmaiIME" <<'MOCK'
#!/bin/sh
echo "$actor $*" >> "$work/actual"
exit "${failure:-0}"
MOCK
chmod +x "$app/MacOS/GenmaiIME"
check_install() {
  : > "$work/actual"
  installer=$1 console=$2 /bin/sh "$script" pkg "$3" /
  diff -u - "$work/actual"
}
check_install 0 tester / <<'EXPECTED'
501 --register_input_source
EXPECTED
tap="$work/Caskroom/genmai"
mkdir -p "$tap/old.upgrading" "$tap/new"
sed 's|"${2%/}/Library/Input Methods/[^"]*"|"$work/absent"|' \
  "${2:-$(dirname "$0")/preflight_template.sh}" > "$work/preinstall"
/bin/sh "$work/preinstall" "$tap/new/Genmai.pkg" /
test -e "$work/genmai-upgrade"
check_install 0 tester / <<'EXPECTED'
501 --register_input_source --update
EXPECTED
rm "$work/genmai-upgrade"
rmdir "$tap/old.upgrading"
/bin/sh "$work/preinstall" "$tap/new/Genmai.pkg" /
test ! -e "$work/genmai-upgrade"
check_install 501 tester "$work/home/" <<'EXPECTED'
501 --register_input_source
EXPECTED
check_install 0 loginwindow / </dev/null
check_install 502 tester "$work/home/" </dev/null
failure=1 check_install 0 tester / 2>"$work/failure" <<'EXPECTED'
501 --register_input_source
EXPECTED
grep -q 'After logging back in' "$work/failure"
unset failure COMMAND_LINE_INSTALL
check_install 0 tester / <<'EXPECTED'
501 --register_input_source --welcome
EXPECTED
check_install 501 tester "$work/home/" <<'EXPECTED'
501 --register_input_source --welcome
EXPECTED
mkdir "$work/absent"
/bin/sh "$work/preinstall" pkg /
check_install 0 tester / <<'EXPECTED'
501 --register_input_source --update
EXPECTED
rm "$work/genmai-upgrade"
local_app="$work/test home/Library/Input Methods/Genmai.app"
mkdir -p "$local_app/Contents"
plutil -create xml1 "$local_app/Contents/Info.plist"
plutil -insert CFBundleIdentifier -string other "$local_app/Contents/Info.plist"
check_install 0 tester / <<'EXPECTED'
501 --register_input_source --welcome
EXPECTED
plutil -replace CFBundleIdentifier -string io.github.subdiox.genmai.inputmethod.Japanese "$local_app/Contents/Info.plist"
check_install 0 tester / <<'EXPECTED'
501 remove shadow
501 --register_input_source --update
EXPECTED
echo 'OK: single console-user registration, upgrades, shadow copies, login window and deferred setup'
