#!/bin/sh
# Register once in the console user's GUI session. Installer requests a logout.
# Leave the current input source, running IME and macOS agents alone.
DESTINATION=${2%/}
APP="$DESTINATION/Library/Input Methods/@@@GENMAI_APP_NAME@@@"
INSTALL_UID=$(/usr/bin/id -u) || exit 1
CONSOLE_USER=$(/usr/bin/stat -f%Su /dev/console) || exit 0
case "$CONSOLE_USER" in ""|root|loginwindow|_mbsetupuser) exit 0 ;; esac
USER_ID=$(/usr/bin/id -u "$CONSOLE_USER") || exit 0
if [ "$USER_ID" = 0 ] || { [ "$INSTALL_UID" != 0 ] && [ "$INSTALL_UID" != "$USER_ID" ]; }; then
  exit 0
fi

as_user() {
  if [ "$INSTALL_UID" = 0 ]; then
    /bin/launchctl asuser "$USER_ID" /usr/bin/sudo -H -u "$CONSOLE_USER" "$@"
  else
    "$@"
  fi
}

set --
if [ -f "$(dirname "$0")/genmai-upgrade" ]; then set -- --update; fi
if [ -z "$DESTINATION" ]; then
  # An earlier per-user copy would shadow the system bundle. Only remove
  # Genmai itself and do so with the console user's permissions.
  USER_HOME=$(/usr/bin/dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | /usr/bin/sed -n 's/^NFSHomeDirectory: //p')
  LOCAL_APP="$USER_HOME/Library/Input Methods/@@@GENMAI_APP_NAME@@@"
  if [ -n "$USER_HOME" ] && [ "$LOCAL_APP" != "$APP" ] && [ -d "$LOCAL_APP" ] && [ ! -L "$LOCAL_APP" ] &&
     [ "$(as_user /usr/bin/plutil -extract CFBundleIdentifier raw "$LOCAL_APP/Contents/Info.plist" 2>/dev/null)" = io.github.subdiox.genmai.inputmethod.Japanese ]; then
    set -- --update
    as_user /bin/rm -rf "$LOCAL_APP" || exit 1
  fi
fi

# Never open a model download window just before logout or from Homebrew.
if [ "$#" = 0 ] && [ "${COMMAND_LINE_INSTALL:-}" != 1 ]; then set -- --welcome; fi
if ! as_user "$APP/Contents/MacOS/GenmaiIME" --register_input_source "$@"; then
  echo "Genmai: After logging back in, add Genmai under System Settings > Keyboard > Input Sources." >&2
fi
exit 0
