#!/bin/bash
# install.sh: copies net-guard.sh to ~/.local/bin, creates the config folder from the
# examples (never overwrites yours) and loads a LaunchAgent that runs it when macOS reports a
# connection change and every 2 minutes.
# Input: none, except one question (k or d, on the terminal) when it finds a record left by an
# early, unreleased version (with no terminal to ask, it stops there, nothing changed). Output: installed files and a loaded LaunchAgent; prints the next steps.
# Why this approach: everything is checked and staged first, so a failed check changes
# nothing. Once the running copy is unloaded, every failure, and an interrupt (Ctrl-C) until the new
# copy is loaded, goes through rollback(), which puts the previous install back and says whether it
# is running again.
set -euo pipefail
cd "$(dirname "$0")"
LABEL=local.net-guard
BIN="$HOME/.local/bin/net-guard.sh"
CONF="$HOME/.config/net-guard"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"
die() { echo "install: $*" >&2; exit 1; }

# --- checks: nothing is changed until these pass ---
[ "$(uname)" = Darwin ] || die "net-guard is for macOS only."
launchctl print "$DOMAIN" >/dev/null 2>&1 \
  || die "no logged-in desktop session ($DOMAIN). Run this in Terminal on the Mac itself, not over SSH."
[ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ] \
  || [ -x "$HOME/Applications/Tailscale.app/Contents/MacOS/Tailscale" ] \
  || die "Tailscale app not found. Install it from tailscale.com or the Mac App Store first."
# The same python3 list net-guard.sh uses when launchd runs it (its PATH is short), so a
# python3 only your shell can find doesn't pass here and then fail in the LaunchAgent.
PY=""
for c in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
  [ -x "$c" ] || continue
  if [ "$c" = /usr/bin/python3 ] && ! xcode-select -p >/dev/null 2>&1; then continue; fi
  "$c" -c 'import json, plistlib' 2>/dev/null && { PY=$c; break; }
done
[ -n "$PY" ] || die "python3 not found. Install Apple's Command Line Tools: xcode-select --install"
# launchctl print fails both when the job isn't loaded and when launchd can't be asked. Only
# "Could not find service" means it isn't loaded; anything else stops here, nothing changed.
was_loaded=""
if probe=$(launchctl print "$DOMAIN/$LABEL" 2>&1); then
  was_loaded=yes
elif ! printf '%s' "$probe" | grep -q 'Could not find service'; then
  die "could not tell whether $LABEL is loaded ($probe). Nothing changed."
fi
major=$(sw_vers -productVersion | cut -d. -f1)
if [ "$major" -lt 14 ]; then
  echo "Note: on macOS before 14 net-guard can't read Wi-Fi names, so every Wi-Fi counts as untrusted." >&2
fi
# An early, unreleased version of net-guard kept its last-Wi-Fi record with one checksum of both
# settings files joined. That checksum can't see a line moved between config and trusted.txt, so a
# hand-picked exit node carried over from such a record could outlive an edit that changed whether
# that Wi-Fi is trusted. Ask whether to keep it (net-guard then keeps it only if it was a hand pick)
# or let net-guard decide from the settings now. No terminal to ask: stop here, nothing changed,
# since keeping or undoing a hand pick is the user's call. Nothing changes yet;
# the record is set aside after the running copy is unloaded, so that copy can't write it again.
# A copy of the record as shown is kept, and after unloading the record must still match it byte
# for byte, so the answer can't apply to a record you weren't shown.
STATE="$CONF/last-wifi"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
older_form() {  # older_form FILE: line 1 ends in the joined checksum (digits only)
  local first last
  first=$(sed -n 1p "$1" 2>/dev/null) || return 1
  case "$first" in *'|'*'|'*) ;; *) return 1 ;; esac
  last=${first##*|}
  case "$last" in ''|*[!0-9]*) return 1 ;; esac
  return 0
}
old_state=""
on_fail=die  # rollback once the running copy is unloaded
ask_record() {  # shows the record in $STATE, asks k or d, sets old_state; copies it to $tmp/shown
  local wifi ans=""
  cp -p "$STATE" "$tmp/shown" || "$on_fail" "could not read $STATE"
  wifi=$(sed -n 1p "$tmp/shown"); wifi=${wifi%|*}; wifi=${wifi%|*}
  wifi=$(printf '%s' "$wifi" | LC_ALL=C tr -cd '[:print:]')
  [ "$wifi" = "<redacted>" ] && wifi="(name hidden)"
  echo "Found a record from an earlier version of net-guard for the Wi-Fi \"$wifi\"."
  echo "If you picked the exit node by hand there, the new version can keep your pick. It can't check"
  echo "that your settings still say the same about that Wi-Fi: a line moved between config and"
  echo "trusted.txt since then could have changed whether it is trusted."
  if [ -t 0 ]; then
    printf 'Keep your pick (k), or let net-guard decide from your settings now (d)? [d] '
    read -r ans || ans=""
  else
    "$on_fail" "no terminal to ask about that record, so nothing was installed. Run install.sh in Terminal to answer."
  fi
  case "$ans" in
    k|K|keep)
      old_state=""
      echo "Keeping it: net-guard keeps it only if it was a hand pick. If that Wi-Fi is untrusted and its"
      echo "name is hidden or its router can't be read, a hand pick there lasts an hour, from the first check"
      echo "(or ends at that check, if the Mac's clock can't be read then)." ;;
    *) old_state=yes; echo "net-guard will decide from your settings." ;;
  esac
}
older_form "$STATE" && ask_record

# --- stage ---
cp net-guard.sh "$tmp/net-guard.sh"; chmod 755 "$tmp/net-guard.sh"
# Built with plistlib so any path is written correctly, then checked with plutil.
"$PY" - "$tmp/plist" "$LABEL" "$BIN" <<'EOF'
import plistlib, sys
out, label, script = sys.argv[1:]
with open(out, "wb") as f:
    plistlib.dump({
        "Label": label,
        "ProgramArguments": ["/bin/bash", script],
        "WatchPaths": ["/Library/Preferences/SystemConfiguration", "/private/var/run/resolv.conf"],
        "RunAtLoad": True,
        "StartInterval": 120,
        "ThrottleInterval": 5,
    }, f)
EOF
plutil -lint "$tmp/plist" >/dev/null || die "the LaunchAgent file failed plutil's check"

# --- install ---
mkdir -p "$HOME/.local/bin" "$CONF" "$HOME/Library/LaunchAgents"
[ -f "$CONF/config" ] || cp config.example "$CONF/config"
[ -f "$CONF/trusted.txt" ] || cp trusted.txt.example "$CONF/trusted.txt"
[ -f "$BIN" ] && cp -p "$BIN" "$tmp/old-bin"
[ -f "$PLIST" ] && cp -p "$PLIST" "$tmp/old-plist"

# Once the old copy is unloaded (below), any failure puts the previous install back and says
# whether it is running again.
rollback() {  # rollback REASON
  trap '' INT TERM HUP  # a second Ctrl-C can't cut the restore short
  echo "install: $1" >&2
  local ok=yes e
  if [ -f "$tmp/old-bin" ]; then cp -p "$tmp/old-bin" "$BIN" || ok=""; else rm -f "$BIN" || ok=""; fi
  if [ -f "$tmp/old-plist" ]; then cp -p "$tmp/old-plist" "$PLIST" || ok=""; else rm -f "$PLIST" || ok=""; fi
  if [ -f "$tmp/old-state" ]; then cp -p "$tmp/old-state" "$STATE" || ok=""; fi
  [ -n "$ok" ] || echo "install: could not fully restore $BIN, $PLIST and $STATE; check them by hand." >&2
  if [ -n "$was_loaded" ] && [ -f "$PLIST" ]; then
    if e=$(launchctl bootstrap "$DOMAIN" "$PLIST" 2>&1); then
      echo "install: the previous version is back and running." >&2
    else
      echo "install: the previous version is back but did NOT start: $e" >&2
      echo "install: start it with:  launchctl bootstrap $DOMAIN $PLIST" >&2
    fi
  elif [ -n "$was_loaded" ]; then
    echo "install: the previous version is NOT running (its LaunchAgent file is missing)." >&2
  else
    echo "install: nothing was running before, and nothing is running now." >&2
  fi
  exit 1
}

if [ -n "$was_loaded" ]; then
  err=$(launchctl bootout "$DOMAIN/$LABEL" 2>&1) || die "could not unload the running copy: $err (nothing changed)"
fi
# From here until the new copy is loaded nothing guards Wi-Fi changes, so an interrupt (Ctrl-C at the
# question below, a closed terminal) puts the previous install back too, instead of leaving it unloaded.
trap 'rollback "stopped before the new copy was loaded (interrupted); nothing was installed"' INT TERM HUP

# The running copy is unloaded now, so the record can't change again. If it differs from the one
# shown (or one appeared after the check), ask again on a terminal; with no terminal, put everything
# back and say so: no answer was given for that record.
on_fail=rollback
if [ -f "$tmp/shown" ]; then cmp -s "$STATE" "$tmp/shown" && changed="" || changed=yes
else older_form "$STATE" && changed=yes || changed=""; fi
if [ -n "$changed" ]; then
  if ! older_form "$STATE"; then
    old_state=""  # no record in the earlier form now (removed, or rewritten in the current form): nothing to keep or set aside
  elif [ -t 0 ]; then
    if [ -f "$tmp/shown" ]; then
      echo "The Wi-Fi record changed after it was checked (the running copy wrote a new one). Asking again:"
    else
      echo "A Wi-Fi record from the earlier version was written after the check (by the running copy). Asking about it:"
    fi
    ask_record
  else
    rollback "the Wi-Fi record from the earlier version changed while installing (the running copy wrote a new one); nothing was installed. Run install.sh again."
  fi
fi
# Decide from the settings: set the earlier version's record aside (put back if this install fails).
if [ -n "$old_state" ] && older_form "$STATE"; then
  mv "$STATE" "$tmp/old-state" || rollback "could not set aside $STATE"
fi
mv "$tmp/net-guard.sh" "$BIN" || rollback "could not copy net-guard.sh to $BIN"
mv "$tmp/plist" "$PLIST" || rollback "could not write $PLIST"

# launchd can take a moment to let go of an unloaded copy, so try three times.
for try in 1 2 3; do
  if err=$(launchctl bootstrap "$DOMAIN" "$PLIST" 2>&1); then trap - INT TERM HUP; break; fi
  [ "$try" = 3 ] && rollback "could not load $PLIST: $err"
  sleep 2
done

# net-guard's warnings are macOS notifications, which macOS shows under "Script Editor". If
# Script Editor isn't allowed to notify, they are dropped without an error, so send one now and
# say where to allow it. In the background, so a stuck notification call can't hold the installer.
(osascript -e 'display notification "Test from the installer. If you see this, notifications from scripts are allowed." with title "Net Guard"' \
  >/dev/null 2>&1 &)

echo "Installed. It does nothing until you set your exit node. Next:"
echo "  1. Put your exit node in $CONF/config"
echo "  2. Put the Wi-Fi names you trust in $CONF/trusted.txt"
echo "  3. Let scripts read Wi-Fi names (see the README first):  sudo ipconfig setverbose 1"
echo "  4. Check it:  NET_GUARD_DRY=1 $BIN"
echo "  5. A \"Net Guard\" test notification was just sent. If it didn't show, allow notifications for"
echo "     Script Editor in System Settings > Notifications (macOS shows script notifications under"
echo "     that name). Until then its warnings only reach the log."
echo "Log: ~/Library/Logs/net-guard.log"
