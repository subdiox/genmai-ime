#!/bin/sh
# Port of mozc/src/mac/installer/postflight_template.sh (3.35.6354).
#
# The C++ kills the running GenmaiConverter (launched on demand by its LaunchAgent) so that the next key press
# starts the new server. In the Swift port the converter runs inside the input method process (GenmaiIME), so
# that process is killed instead; macOS relaunches the input method from the new bundle when it is next used.
# Then the input source is registered (and enabled / selected on a new installation) for the console user,
# like the C++ (`Mozc --register_input_source`; here GenmaiIME, see Sources/GenmaiIME/main.swift).
#
# Not in Mozc: the package installs either for all users (/Library/Input Methods, run as root) or only for the
# installing user (~/Library/Input Methods, the "Install for me only" destination of Installer, run as that user
# without administrator rights). $2 is the destination: "/" or the user's home folder. For all users, a copy in
# the console user's ~/Library/Input Methods (an earlier per-user install or a development copy) has the same
# bundle identifier and would shadow the installed one: it is removed. Then the welcome window opens once per
# user (a marker in the profile, so updates do not open it again).
DESTINATION=${2%/}
APP="$DESTINATION/Library/Input Methods/@@@GENMAI_APP_NAME@@@"
HELPER="$APP/Contents/Helpers/GenmaiInputSourceTool"
INSTALL_UID=$(/usr/bin/id -u) || exit 1

# Sandboxed clients can still be reading the system input source cache when
# the console user's TIS list already reports every mode as enabled.
if [ -z "$DESTINATION" ]; then
  if [ "$INSTALL_UID" != 0 ] || ! "$HELPER" --register-system; then
    echo "Genmai: could not register the system input method." >&2
    exit 1
  fi
fi

CONSOLE_USER=`/usr/bin/stat -f%Su /dev/console`

# Enabling and selecting input modes require the console user's GUI session.
case "$CONSOLE_USER" in ""|root|loginwindow|_mbsetupuser) exit 0 ;; esac
USER_ID=$(/usr/bin/id -u "$CONSOLE_USER") || exit 0
if [ "$INSTALL_UID" != 0 ] && [ "$INSTALL_UID" != "$USER_ID" ]; then
  exit 0
fi
as_user() {
  if [ "$INSTALL_UID" = 0 ]; then
    /bin/launchctl asuser "$USER_ID" /usr/bin/sudo -H -u "$CONSOLE_USER" "$@"
  else
    "$@"
  fi
}

# Pass the same policy to registration, retries and the fresh-process check.
set --
if [ -f "$(dirname "$0")/genmai-upgrade" ]; then set -- --update; fi
if [ -z "$DESTINATION" ] && [ -n "$CONSOLE_USER" ] && [ "$CONSOLE_USER" != "root" ]; then
  USER_HOME=`/usr/bin/dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | /usr/bin/awk '{print $2}'`
  if [ -n "$USER_HOME" ] && [ -d "$USER_HOME/Library/Input Methods/@@@GENMAI_APP_NAME@@@" ]; then
    set -- --update
    /bin/rm -rf "$USER_HOME/Library/Input Methods/@@@GENMAI_APP_NAME@@@"
  fi
fi
as_user /usr/bin/killall GenmaiIME > /dev/null 2>&1 || true

IME="$APP/Contents/MacOS/GenmaiIME"
as_user "$IME" --register_input_source "$@"
# Allow Launch Services to publish the bundle. Retry only the verification
# first, so a delayed registration does not cause repeated permission prompts.
if ! as_user "$IME" --verify_input_sources "$@"; then
  /bin/sleep 1
  if ! as_user "$IME" --verify_input_sources "$@"; then
    as_user "$IME" --register_input_source "$@"
    /bin/sleep 1
    if ! as_user "$IME" --verify_input_sources "$@"; then
      echo "Genmai: input sources incomplete. Check System Settings > Keyboard > Input Sources." >&2
    fi
  fi
fi

# Do this only once, after TIS has finished publishing the new list.
as_user "$HELPER" --reload-menu || echo "Genmai: could not reload the input menu." >&2

if [ "$COMMAND_LINE_INSTALL" != "1" ]; then
  as_user /usr/bin/open -n "$APP/Contents/Resources/Genmai.app" --args --mode=welcome || true
fi
exit 0
