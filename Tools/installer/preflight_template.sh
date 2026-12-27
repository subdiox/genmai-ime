#!/bin/sh
# The scripts directory belongs to this installation and is discarded by Installer.
# Check before the payload is replaced, even if all of this user's modes are off.
marker="$(dirname "$0")/genmai-upgrade"
if [ -d "${2%/}/Library/Input Methods/@@@GENMAI_APP_NAME@@@" ]; then
  /usr/bin/touch "$marker" || exit 1
elif [ -z "${2%/}" ]; then
  # brew upgrade uninstalls the previous package first and keeps its staged
  # version in Caskroom/genmai/<version>.upgrading until the new install succeeds.
  case "$1" in
    */Caskroom/genmai/*/Genmai.pkg)
      for previous in "${1%/*/*}"/*.upgrading; do
        if [ -d "$previous" ]; then
          /usr/bin/touch "$marker" || exit 1
          break
        fi
      done ;;
  esac
fi
exit 0
