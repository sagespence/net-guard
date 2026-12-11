#!/bin/bash
# uninstall.sh: unloads the LaunchAgent and removes the script. Leaves your config and log.
# Input: none. Output: LaunchAgent and ~/.local/bin/net-guard.sh removed, or an error and
# nothing removed if the LaunchAgent can't be unloaded or launchd can't say whether it is loaded.
set -euo pipefail
LABEL=local.net-guard
DOMAIN="gui/$(id -u)"
# launchctl print fails both when the job isn't loaded and when launchd can't be asked (for
# example over SSH). Only "Could not find service" means it isn't loaded.
if probe=$(launchctl print "$DOMAIN/$LABEL" 2>&1); then
  if ! err=$(launchctl bootout "$DOMAIN/$LABEL" 2>&1); then
    echo "uninstall: could not unload $LABEL: $err (nothing removed)" >&2
    exit 1
  fi
else
  rc=$?
  if ! printf '%s' "$probe" | grep -q 'Could not find service'; then
    echo "uninstall: could not tell whether $LABEL is loaded (launchctl exit $rc: $probe). Nothing removed." >&2
    echo "uninstall: run it in Terminal on the Mac itself, not over SSH." >&2
    exit 1
  fi
fi
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist" "$HOME/.local/bin/net-guard.sh" \
      "$HOME/.config/net-guard/last-wifi"
echo "Removed. Your exit node is left as it is now; change it in the Tailscale menu."
echo "Your settings are still in ~/.config/net-guard (delete it if you want)."
echo "If you turned on Wi-Fi name reading for net-guard, turn it back off with:  sudo ipconfig setverbose 0"
