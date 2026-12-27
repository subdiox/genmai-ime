#!/bin/sh
# Exercise real postinstall control flow with disposable bundles and no live GUI commands.
set -eu
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export work COMMAND_LINE_INSTALL=1
script=$work/postinstall
sed -e 's|^APP=.*|APP="$work/Genmai.app"|' \
    -e 's|/usr/bin/id |mock_id |g' -e 's|/usr/bin/stat |mock_stat |g' \
    -e 's|/usr/bin/dscl |mock_dscl |g' -e 's|/bin/launchctl |mock_launchctl |g' \
    -e 's|/usr/bin/killall |mock_killall |g' -e 's|/bin/rm |false |g' \
    -e 's|/usr/bin/open |false |g' -e 's|/bin/sleep |true |g' \
    "${1:-$(dirname "$0")/postflight_template.sh}" > "$work/body"
cat > "$script" <<'MOCK'
mock_id() { if [ "$#" = 1 ]; then echo "$installer"; else echo 501; fi; }
mock_stat() { echo "$console"; }
mock_dscl() { echo "NFSHomeDirectory: $work/home"; }
mock_killall() { :; }
mock_launchctl() {
  [ "$1 $2 $3 $4 $5 $6" = "asuser 501 /usr/bin/sudo -H -u tester" ] || exit 99
  shift 6
  actor=501 "$@"
}
export actor=$installer
MOCK
cat "$work/body" >> "$script"
app="$work/Genmai.app/Contents"
mkdir -p "$app/Helpers" "$app/MacOS"
cat > "$app/Helpers/GenmaiInputSourceTool" <<'MOCK'
#!/bin/sh
echo "$actor $*" >> "$work/actual"
if [ "$1" = --register-system ]; then exit "${failure:-0}"; fi
if [ "$1" = --verify_input_sources ] && [ -f "$work/delay" ]; then
  rm "$work/delay"
  exit 1
fi
MOCK
chmod +x "$app/Helpers/GenmaiInputSourceTool"
cp "$app/Helpers/GenmaiInputSourceTool" "$app/MacOS/GenmaiIME"
check_install() {
  : > "$work/actual"
  installer=$1 console=$2 /bin/sh "$script" pkg "$3" /
  diff -u - "$work/actual"
}
check_install 0 tester / <<'EXPECTED'
0 --register-system
501 --register_input_source
501 --verify_input_sources
501 --reload-menu
EXPECTED
tap="$work/Caskroom/genmai"
mkdir -p "$tap/2.0.2.upgrading" "$tap/2.0.3"
sed 's|"${2%/}/Library/Input Methods/[^"]*"|"$work/absent"|' \
  "${2:-$(dirname "$0")/preflight_template.sh}" > "$work/preinstall"
/bin/sh "$work/preinstall" "$tap/2.0.3/Genmai.pkg" /
test -e "$work/genmai-upgrade"
touch "$work/delay"
check_install 0 tester / <<'EXPECTED'
0 --register-system
501 --register_input_source --update
501 --verify_input_sources --update
501 --verify_input_sources --update
501 --reload-menu
EXPECTED
rm "$work/genmai-upgrade"
rmdir "$tap/2.0.2.upgrading"
/bin/sh "$work/preinstall" "$tap/2.0.3/Genmai.pkg" /
test ! -e "$work/genmai-upgrade"
check_install 501 tester "$work/home/" <<'EXPECTED'
501 --register_input_source
501 --verify_input_sources
501 --reload-menu
EXPECTED
check_install 0 loginwindow / <<'EXPECTED'
0 --register-system
EXPECTED
: > "$work/actual"
if installer=0 console=tester failure=1 /bin/sh "$script" pkg / / 2>"$work/failure"; then exit 1; fi
[ "$(cat "$work/actual")" = '0 --register-system' ]
echo 'OK: system, upgrade, per-user, login window and registration failure'
