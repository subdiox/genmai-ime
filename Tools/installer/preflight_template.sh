#!/bin/sh
# The scripts directory belongs to this installation and is discarded by Installer.
# Check before the payload is replaced, even if all of this user's modes are off.
if [ -d "${2%/}/Library/Input Methods/@@@GENMAI_APP_NAME@@@" ]; then
  touch "$(dirname "$0")/genmai-upgrade" || exit 1
fi
exit 0
