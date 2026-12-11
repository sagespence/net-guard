#!/bin/bash
# net-guard: turns your Tailscale exit node on when your Mac joins Wi-Fi you
# don't trust, and off again when you're back on one you do.
#
# Input:  the Wi-Fi port (from `networksetup`), whether it is connected (`ifconfig`), its
#         name and router (`ipconfig`), the router's hardware address (`arp`);
#         `tailscale status --json` and `tailscale debug prefs` (the exit node you selected);
#         the config file ~/.config/net-guard/config (exit_node=<name, full name or IP>);
#         the trusted list ~/.config/net-guard/trusted.txt (one Wi-Fi name per line).
#         Test overrides (don't set these globally): NET_GUARD_SSID, NET_GUARD_ROUTER,
#         NET_GUARD_ROUTER_MAC, NET_GUARD_TAILSCALE, NET_GUARD_DIR (config folder), NET_GUARD_LOG,
#         NET_GUARD_SETTLE (seconds to wait first), NET_GUARD_TIMEOUT (seconds each Tailscale or
#         notification call may take, default 20), NET_GUARD_RETRY_GAP (seconds between the extra
#         read-backs after a change that timed out, default 2), NET_GUARD_READBACK (seconds all
#         read-backs after one change may take together, default 30), NET_GUARD_DRY=1 (decide,
#         print, change nothing).
# Output: sets or clears the exit node, posts a macOS notification when it changes something
#         or can't, appends one line per decision to ~/Library/Logs/net-guard.log.
#         Exit 0 on success or nothing to do, 1 if Tailscale refused a change (or didn't answer
#         in time and the change isn't showing),
#         2 if not set up (no config, example value, exit node not found, no tailscale or python3).
#
# Why this approach: launchd runs it when macOS reports a connection change and every two
# minutes. It acts once per Wi-Fi connection: name + router + your two settings files, plus the
# router's hardware address when it can be read. After that it remembers which exit node it left
# in place, and if you change the exit node by hand it leaves your choice alone until you leave
# that Wi-Fi or edit the settings (at most an hour on untrusted Wi-Fi whose name is hidden or
# whose router hardware can't be read, because then a different Wi-Fi could look the same). It only ever turns off the
# exit node from your config, never another one you picked, and it only turns yours on when
# Tailscale's own settings show no exit node selected. An unreadable Wi-Fi name counts as
# untrusted. It never points traffic at an exit node Tailscale reports offline, because that
# would cut your internet; it keeps checking and switches over once the node is back. If it
# can't read Tailscale's state (not running yet, logged out) it changes nothing. Right before
# any change it reads the Wi-Fi, then Tailscale, then the Wi-Fi and your two settings files once
# more, and skips the change if anything moved in between. If Tailscale twice doesn't confirm the
# same change on one Wi-Fi, it stops changing the exit node there and tells you. Tailscale's
# automatic exit node mode counts as your own pick and is left alone.

DIR="${NET_GUARD_DIR:-$HOME/.config/net-guard}"
CONFIG="$DIR/config"
TRUSTED="$DIR/trusted.txt"
STATE="$DIR/last-wifi"
LOG="${NET_GUARD_LOG:-$HOME/Library/Logs/net-guard.log}"
DRY="${NET_GUARD_DRY:-}"
MANUAL_MAX=3600  # seconds a hand change is honoured on untrusted Wi-Fi that could be another Wi-Fi
TIMEOUT="${NET_GUARD_TIMEOUT:-20}"
RETRY_GAP="${NET_GUARD_RETRY_GAP:-2}"
READBACK_MAX="${NET_GUARD_READBACK:-30}"
# seconds a change Tailscale didn't confirm is still watched for once net-guard stops retrying it
PENDING_MAX=600
# The Tailscale app binary can open as an app when run from a script unless told it is the CLI.
export TAILSCALE_BE_CLI=1

TS="${NET_GUARD_TAILSCALE:-}"
if [ -z "$TS" ]; then
  # The Tailscale app only. A tailscale in /usr/local/bin can be Homebrew's formula, which
  # can't use exit nodes on macOS (per Tailscale's docs), so it is not used.
  for c in /Applications/Tailscale.app/Contents/MacOS/Tailscale "$HOME/Applications/Tailscale.app/Contents/MacOS/Tailscale"; do
    [ -x "$c" ] && { TS=$c; break; }
  done
fi

# Wi-Fi names come from whoever runs the Wi-Fi: control characters are replaced before
# anything is written to the log or shown, so a name can't fake log lines.
clean() { printf '%s' "$*" | LC_ALL=C tr '\000-\037\177' '?'; }
log() {
  [ -n "$DRY" ] && return
  mkdir -p "$(dirname "$LOG")"; echo "$(date '+%Y-%m-%d %H:%M:%S %z') $(clean "$*")" >> "$LOG"
}
# True if MESSAGE is already the last log line, so a repeating state logs (and notifies) once.
logged_last() { tail -1 "$LOG" 2>/dev/null | grep -qF -- "$(clean "$1")"; }
log_once() { logged_last "$1" || log "$1"; }

# limit SECONDS COMMAND...: runs COMMAND and stops it after SECONDS (exit 124), so a hung
# Tailscale or notification call can't hold the job open (launchd starts no new run of a job
# that is still running). Before python3 is found (only when stopping early) it runs COMMAND as is.
LIMIT_PY='import subprocess, sys
try: sys.exit(subprocess.run(sys.argv[2:], timeout=float(sys.argv[1])).returncode)
except subprocess.TimeoutExpired: sys.exit(124)
except OSError: sys.exit(127)'
limit() { local s=$1; shift; if [ -n "${PY:-}" ]; then "$PY" -c "$LIMIT_PY" "$s" "$@"; else "$@"; fi; }

# Wi-Fi names are passed to osascript as arguments, never pasted into the script text,
# so Wi-Fi named with quotes can't run AppleScript on your Mac.
notify() {
  [ -n "$DRY" ] && return
  limit "$TIMEOUT" osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' \
    -e 'end run' -- "$1" "$(clean "$2")" >/dev/null 2>&1
}

# stop MESSAGE [tell [HINT]]: log once (with "tell", also notify once, adding HINT), then exit 2.
stop() {
  if ! logged_last "$1: doing nothing"; then
    log "$1: doing nothing"
    [ -n "${2:-}" ] && notify "Net Guard" "Can't manage your exit node: $1.${3:+ $3}"
  fi
  echo "net-guard: $1" >&2; exit 2
}

# Both settings files are read once, here. The exit node and the trusted list are taken from these
# bytes and the fingerprint is taken of the same bytes, so the run can't decide on one version of
# your settings and fingerprint another. Right before any change the files are read again and each
# is compared with the bytes read here (recheck), so an edit made at any point after this (during
# the settle wait, the Wi-Fi read or Tailscale's answer) changes nothing now; the next run uses it.
# (The x keeps a trailing newline, which $(...) would drop.)
conf_text=$(cat "$CONFIG" 2>/dev/null; printf x); conf_text=${conf_text%x}
trusted_text=$(cat "$TRUSTED" 2>/dev/null; printf x); trusted_text=${trusted_text%x}
# Each file gets its own labelled checksum and length, so a line moved from the end of one file to
# the start of the other changes the fingerprint (one checksum of both joined together would not).
fp() { printf '%s' "$1" | cksum | awk '{print $1 "." $2}'; }
sums="config:$(fp "$conf_text");trusted:$(fp "$trusted_text")"
# exit_node=<value>; anything after # is a comment, quotes and spaces are dropped.
exit_node=$(printf '%s' "$conf_text" | grep -E '^[[:space:]]*exit_node[[:space:]]*=' | tail -1 | cut -d= -f2- \
  | sed 's/#.*//' | tr -d '[:space:]"'"'")
[ -z "$exit_node" ] && stop "no exit_node set in $CONFIG"
# The example value means you haven't set it up yet.
[ "$exit_node" = "my-exit-node" ] && stop "exit_node in $CONFIG is still the example value"
[ -z "$TS" ] && stop "Tailscale app not found"

# python3 reads Tailscale's JSON. install.sh checks this same list, so the installer and the
# LaunchAgent (whose PATH is short) agree on which python3 is used.
# Without Command Line Tools, /usr/bin/python3 is a stub that pops up an install dialog: skip it.
PY=""
for c in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
  [ -x "$c" ] || continue
  if [ "$c" = /usr/bin/python3 ] && ! xcode-select -p >/dev/null 2>&1; then continue; fi
  "$c" -c 'import json' 2>/dev/null && { PY=$c; break; }
done
[ -z "$PY" ] && stop "python3 not found (install Command Line Tools: xcode-select --install)"

# read_wifi sets onwifi (yes when the Wi-Fi port is connected, whether or not a name or router
# can be read), ssid, router and mac (the router's hardware address, lowercase, "" if unreadable).
read_wifi() {
  onwifi=""; ssid=""; router=""; mac=""
  if [ -z "${NET_GUARD_SSID+x}" ]; then
    local dev
    dev=$(networksetup -listallhardwareports 2>/dev/null \
      | awk '/^Hardware Port: (Wi-Fi|AirPort)$/{getline; sub(/^Device: /, ""); print; exit}')
    if [ -n "$dev" ] && ifconfig "$dev" 2>/dev/null | grep -q 'status: active'; then
      onwifi=yes
      router=$(ipconfig getoption "$dev" router 2>/dev/null)
      ssid=$(ipconfig getsummary "$dev" 2>/dev/null | awk '/^ +SSID : /{sub(/^ +SSID : /, ""); print; exit}')
      # No name line (older macOS, or a format change) counts as a hidden name: untrusted.
      [ -z "$ssid" ] && ssid="<redacted>"
      # The router's hardware address tells apart two Wi-Fi that share a name and router
      # address. Asked on the Wi-Fi port, so Ethernet on the same router address can't answer.
      [ -n "$router" ] && mac=$(arp -n -i "$dev" "$router" 2>/dev/null \
        | awk '{for (i = 1; i < NF; i++) if ($i == "at") { print $(i + 1); exit }}')
    fi
  else
    ssid="$NET_GUARD_SSID"; router="$NET_GUARD_ROUTER"; mac="${NET_GUARD_ROUTER_MAC:-}"
    [ -n "$ssid" ] && onwifi=yes
  fi
  mac=$(printf '%s' "$mac" | tr 'A-F' 'a-f')
  case "$mac" in *:*:*:*:*:*) ;; *) mac="" ;; esac  # "(incomplete)" or nothing: unreadable
  return 0
}
# trust_of sets trusted=yes when the Wi-Fi name in $ssid is on your trusted list (as read above).
trust_of() {
  trusted=no
  if [ "$ssid" != "<redacted>" ]; then
    # Lines starting with # are comments.
    printf '%s' "$trusted_text" | grep -v -e '^[[:space:]]*#' | grep -qxF -- "$ssid" && trusted=yes
  fi
  return 0
}
[ -z "${NET_GUARD_SSID+x}" ] && sleep "${NET_GUARD_SETTLE:-3}"  # let a new connection settle first
read_wifi
seen="$onwifi|$ssid|$router"; seen_mac=$mac  # what was read, compared again right before any change

if [ -z "$onwifi" ]; then
  # Not on Wi-Fi: nothing to decide. Forget the last Wi-Fi, so rejoining it starts fresh.
  if [ -n "$DRY" ]; then echo "DRY not on Wi-Fi: nothing to do"; exit 0; fi
  rm -f "$STATE"; exit 0
fi

label=$(clean "$ssid"); [ "$ssid" = "<redacted>" ] && label="unknown Wi-Fi (name hidden)"
key="$ssid|$router|$sums"

# Ask Tailscale. ts_read sets: result node_ip online current
#   result  OK, UNKNOWN (status unreadable or Tailscale not running), NOPREFS (its settings
#           unreadable), NOTFOUND, AMBIGUOUS, NOTEXIT (the machine isn't offered as an exit node)
#   node_ip the exit node's Tailscale IP; current the exit node selected now (an IP), "none",
#           or "other" (selected in Tailscale's settings but not in its machine list right now).
# The node is matched by Tailscale IP (compared as addresses), then full MagicDNS name, then
# its first label, then its OS hostname, and must be the only match at that level. The same IP
# is then given to `tailscale set`, so the node checked is the node set. ONLINE is Tailscale's
# own report that the node is connected; it does not prove traffic gets through.
# The selection comes from Tailscale's settings (`debug prefs`), because Tailscale keeps a
# selected exit node there even after that node drops out of `status`. "none" means the
# settings and `status` both show nothing selected, and automatic mode is off. Each Tailscale
# call gets $TIMEOUT seconds.
read -r -d '' TS_PY <<'PYEOF'
import sys, json, subprocess, ipaddress, time
ts, want, limit = sys.argv[1], sys.argv[2].strip().lower().rstrip("."), float(sys.argv[3])
# Optional 4th argument: a deadline on the Mac's monotonic clock (see mono), shared by every call of this read.
end = float(sys.argv[4]) if len(sys.argv) > 4 and sys.argv[4] else 0.0
def ask(*args):
    t = limit
    if end:
        t = min(limit, end - time.clock_gettime(time.CLOCK_MONOTONIC))
        if t <= 0: return None
    try:
        r = subprocess.run([ts, *args], capture_output=True, timeout=t)
        v = json.loads(r.stdout) if r.returncode == 0 else None
    except Exception:
        v = None
    return v if isinstance(v, dict) else None
def norm(s):
    try: return str(ipaddress.ip_address(str(s).split("/")[0]))
    except ValueError: return None
def strict(s):
    # The whole value must be an address: "100.64.0.10/garbage" is not one.
    try: return str(ipaddress.ip_address(s))
    except ValueError: return None
def ips(p): return [x for x in (norm(i) for i in (p.get("TailscaleIPs") or [])) if x]
def ip(p):
    l = ips(p); v4 = [i for i in l if ":" not in i]
    return (v4 or l or ["-"])[0]
d = ask("status", "--json")
if not d or d.get("BackendState") != "Running":
    print("UNKNOWN - False -"); sys.exit()
prefs = ask("debug", "prefs")
# Only the shape Tailscale writes is read: ExitNodeID and ExitNodeIP both present as text, the
# IP empty or a real address. Anything else (a renamed key, a new format) changes nothing,
# rather than being read as "nothing selected".
if (prefs is None or not isinstance(prefs.get("ExitNodeID"), str)
        or not isinstance(prefs.get("ExitNodeIP"), str)
        or (prefs["ExitNodeIP"] and strict(prefs["ExitNodeIP"]) is None)):
    print("NOPREFS - False -"); sys.exit()
peers = [p for p in (d.get("Peer") or {}).values() if isinstance(p, dict)]
want_ip = norm(want)
def level(p, n):
    dns = (p.get("DNSName") or "").lower().rstrip(".")
    if n == 0: return want_ip is not None and want_ip in ips(p)
    if n == 1: return bool(dns) and want == dns
    if n == 2: return bool(dns) and want == dns.split(".")[0]
    return want == (p.get("HostName") or "").lower()
match = []
for n in range(4):
    match = [p for p in peers if level(p, n)]
    if match: break
cur = None
sel_id = prefs["ExitNodeID"]
sel_ip = strict(prefs["ExitNodeIP"]) if prefs["ExitNodeIP"] else None
if prefs.get("AutoExitNode"):
    # Automatic mode is checked first: Tailscale also fills ExitNodeID with its automatic pick,
    # and that pick can be the node in your config. Your automatic mode is left alone.
    cur = "other"
elif sel_id:
    owner = next((p for p in peers if p.get("ID") == sel_id), None)
    cur = ip(owner) if owner else "other"
elif sel_ip:
    owner = next((p for p in peers if sel_ip in ips(p)), None)
    cur = ip(owner) if owner else "other"
if cur is None:
    cur = next((ip(p) for p in peers if p.get("ExitNode")), None)
if cur is None and isinstance(d.get("ExitNodeStatus"), dict):
    cur = ip(d["ExitNodeStatus"])
cur = cur or "none"
if not match: print("NOTFOUND -", False, cur)
elif len(match) > 1: print("AMBIGUOUS -", False, cur)
elif not match[0].get("ExitNodeOption"): print("NOTEXIT", ip(match[0]), False, cur)
else: print("OK", ip(match[0]), bool(match[0].get("Online")), cur)
PYEOF
# ts_read [DEADLINE]: with DEADLINE (from mono), every Tailscale call stops by then.
ts_read() {
  result=""; node_ip=""; online=""; current=""
  read -r result node_ip online current <<< "$("$PY" -c "$TS_PY" "$TS" "$exit_node" "$TIMEOUT" "${1:-}" 2>/dev/null)"
  [ -z "$result" ] && result=UNKNOWN
  return 0
}
ts_read

case "$result" in
  UNKNOWN)
    if [ -n "$DRY" ]; then echo "DRY wifi=$label router=$router: Tailscale not running or unreadable, would change nothing"; exit 0; fi
    # Typical at login before the app is up. Change nothing; the next run tries again.
    log_once "Tailscale not running or its status unreadable: changing nothing, will retry"
    exit 0 ;;
  NOPREFS)
    if [ -n "$DRY" ]; then echo "DRY wifi=$label router=$router: can't read Tailscale's exit node setting, would change nothing"; exit 0; fi
    # Without the setting it can't tell whether you picked an exit node, so it changes nothing.
    msg="can't read Tailscale's exit node setting (tailscale debug prefs): changing nothing, will retry"
    if ! logged_last "$msg"; then log "$msg"; notify "Net Guard" "Can't read Tailscale's exit node setting. Changing nothing."; fi
    exit 0 ;;
  NOTFOUND)  stop "exit_node $exit_node not found in your tailnet (use a name or IP from 'tailscale status')" \
               tell "If your internet stops, turn the exit node off in the Tailscale menu." ;;
  AMBIGUOUS) stop "exit_node $exit_node matches more than one machine (use its full name or IP)" tell ;;
  NOTEXIT)   stop "$exit_node is not offered as an exit node (set it up and approve it in the admin console)" \
               tell "If your internet stops, turn the exit node off in the Tailscale menu." ;;
esac

trust_of

# State file: line 1 the Wi-Fi key, line 2 the mode, line 3 the exit node net-guard last
# left in place (IP or "none"), line 4 the router hardware address seen ("" if unreadable),
# line 5 when manual mode started (a stamp, below), line 6 the change Tailscale didn't confirm in
# time (IP or "none"; empty if none was cut off), line 7 when net-guard stopped retrying that change
# (a stamp; 0 while it still retries), line 8 "yes" while the warning that your exit node is
# selected and offline has been given and the condition lasts. Modes: done; offline (waiting for
# the node); failed and offlinefail (Tailscale refused or didn't answer, retry every run); unsure
# (Tailscale twice didn't confirm the same change: no more changes on this Wi-Fi); manual (you
# changed it).
last=$(sed -n 1p "$STATE" 2>/dev/null); mode=$(sed -n 2p "$STATE" 2>/dev/null)
applied=$(sed -n 3p "$STATE" 2>/dev/null); lastmac=$(sed -n 4p "$STATE" 2>/dev/null)
since=$(sed -n 5p "$STATE" 2>/dev/null); pending=$(sed -n 6p "$STATE" 2>/dev/null)
pending_at=$(sed -n 7p "$STATE" 2>/dev/null); warned=$(sed -n 8p "$STATE" 2>/dev/null)

# Time limits (MANUAL_MAX, PENDING_MAX) are kept on the Mac's own clock, not the date: CLOCK_MONOTONIC
# counts seconds since the Mac started, including while it sleeps, and setting the date back or
# forward doesn't move it. It restarts from 0 at every startup, so a stamp is written BOOT:SECONDS
# with this startup's id (kern.bootsessionuuid). A stamp from another startup, one that can't be
# read, or one later than now counts as expired: the hand change or cut-off change it timed is
# forgotten and the Wi-Fi is decided fresh.
# clock: reads now and stamp. Read here, and again when a stop is saved after a change was tried
# (the change and its read-back can take about 50 seconds), so a watch starts when retrying stops.
clock() {
  now=$("$PY" -c 'import time; print(int(time.clock_gettime(time.CLOCK_MONOTONIC)))' 2>/dev/null)
  case "$now" in ''|*[!0-9]*) now="" ;; esac
  stamp=0; [ -n "$now" ] && [ -n "$boot" ] && stamp="$boot:$now"
  return 0
}
boot=$(sysctl -n kern.bootsessionuuid 2>/dev/null)
case "$boot" in ''|*[!A-Za-z0-9-]*) boot="" ;; esac
clock
age() {  # age STAMP: seconds since STAMP, or a number past every limit if it can't be trusted
  local b=${1%:*} t=${1##*:}
  case "$t" in ''|*[!0-9]*) echo 999999999; return 0 ;; esac
  if [ "$stamp" != 0 ] && [ "$1" != "$t" ] && [ "$b" = "$boot" ] && [ "$t" -le "$now" ]; then
    echo $((now - t))
  else
    echo 999999999
  fi
}

# A hand change recorded while the key held one checksum of both settings files joined (the form
# before this one) is kept when that checksum matches the settings read above byte for byte, so
# installing this version over that one doesn't undo it. It is rewritten in the current form now,
# before any change. Only a hand change is kept: one recorded as such, or one made since (the exit
# node now differs both from what net-guard left and from a change it was still watching for).
# Kept, it only ever leaves your own pick alone. That checksum can't see a line moved between the
# two files, so any other record in that form could leave a choice the moved line changed; it is
# decided fresh. install.sh asks before it keeps one. Its times were taken from the date and
# can't be verified, so a kept hand change is timed from now: where it has a time limit (untrusted
# Wi-Fi whose name is hidden or whose router hardware can't be read) it lasts MANUAL_MAX from this
# check, as a hand change made now would (if the Mac's clock can't be read now, stamp is 0, which
# counts as expired: it ends at this check). When the router hardware is read now, was recorded, and
# differs, it is another Wi-Fi with the same name and router address: that Wi-Fi is decided fresh,
# and the record is removed rather than rewritten, so a check that stops before saving can't leave
# it (freshly timed) for a later check that can't read the hardware.
if [ "$last" != "$key" ] && { [ "$mode" = manual ] || { [ "$current" != "$applied" ] && [ "$current" != "$pending" ]; }; } \
   && [ "$last" = "$ssid|$router|$(printf '%s%s' "$conf_text" "$trusted_text" | cksum | tr -d ' \t')" ]; then
  if [ -n "$mac" ] && [ -n "$lastmac" ] && [ "$mac" != "$lastmac" ]; then
    [ -z "$DRY" ] && rm -f "$STATE"
  else
    last=$key
    [ "$mode" = manual ] && since=$stamp
    [ -z "$DRY" ] && printf '%s\n' "$key" "$mode" "$applied" "$lastmac" "$since" "$pending" "$pending_at" "$warned" > "$STATE"
  fi
fi

# Same Wi-Fi connection as last time? Same key, and no different router hardware.
same=""
if [ "$last" = "$key" ]; then
  if [ -n "$mac" ] && [ -n "$lastmac" ] && [ "$mac" != "$lastmac" ]; then same=""; else same=yes; fi
fi
# A hand change on untrusted Wi-Fi whose name is hidden or whose router hardware can't be read
# could carry over to a different Wi-Fi that looks the same (two hidden Wi-Fi on one router share
# its hardware address), so it lasts at most MANUAL_MAX, then it decides fresh.
if [ -n "$same" ] && [ "$mode" = manual ] && [ "$trusted" = no ] \
   && { [ -z "$mac" ] || [ -z "$lastmac" ] || [ "$ssid" = "<redacted>" ]; } \
   && [ "$(age "$since")" -ge "$MANUAL_MAX" ]; then
  same=""
fi
[ -n "$same" ] && [ -z "$mac" ] && mac="$lastmac"
# save MODE APPLIED [SINCE] [PENDING] [PENDING_AT] [WARNED]
save() {
  [ -z "$DRY" ] && printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "$key" "$1" "$2" "$mac" "${3:-0}" "${4:-}" "${5:-0}" "${6:-}" > "$STATE"
}
# set_warned yes|"": records whether the selected-and-offline warning is in force, keeping the rest.
set_warned() {
  save "$mode" "$applied" "$since" "$pending" "$pending_at" "$1"
}
where="wifi=$label router=$router trusted=$trusted"

# A change that Tailscale didn't confirm in time can still go through after net-guard looked.
# If Tailscale now shows exactly that change, it is net-guard's own, not a hand change. (A hand
# change to exactly that setting before the next run looks the same, and is taken the same way.)
# While net-guard still retries the change (failed, offlinefail) it is watched for as long as that
# lasts; once it stopped retrying (done, offline, or unsure after the second try), for PENDING_MAX
# seconds. After that it is forgotten: a change to it is a hand change, and a later cut-off change
# to the same target counts as a first one. Once seen, the cut-off change is reconciled and forgotten.
case "$mode" in done|offline|unsure) [ "$(age "$pending_at")" -le "$PENDING_MAX" ] || pending="" ;; esac
if [ -n "$same" ] && [ -n "$pending" ] && [ "$current" = "$pending" ] && [ "$current" != "$applied" ]; then
  applied=$pending; mode=done
  [ "$pending" = none ] && [ "$trusted" = no ] && mode=offline
  pending=""; save "$mode" "$applied"; log "$where the change that timed out went through (exit node now $current)"
fi

# What a fresh look at this Wi-Fi would do:
#   set (turn yours on), clear (turn yours off), wait (yours is offline and not in use),
#   keep (already right, or another exit node you picked is in use: left alone).
if [ "$trusted" = yes ]; then
  if [ "$current" = "$node_ip" ]; then action=clear; else action=keep; fi
elif [ "$online" = True ]; then
  if [ "$current" = none ]; then action=set; else action=keep; fi
else
  if [ "$current" = "$node_ip" ]; then action=clear
  elif [ "$current" = none ]; then action=wait
  else action=keep; fi
fi

# The final decision, used by both the dry run and the real run:
#   set, clear, wait, keep as above; manual (changed since net-guard left it: hands off from
#   now on); leave (already handled this Wi-Fi: nothing to do); offwarn (hands off, but the exit
#   node from your config is selected and offline, which cuts your internet: say so). $why says why.
decision=$action; why=""
if [ -n "$same" ]; then
  if [ "$mode" = manual ]; then
    decision=leave; why="you changed the exit node by hand on this Wi-Fi"
  elif [ "$current" != "$applied" ]; then
    decision=manual; why="exit node changed by hand (now $current): leaving it alone on this Wi-Fi"
  else
    case "$mode" in
      done)
        # One exception: the exit node net-guard turned on has gone offline while in use
        # (that cuts the internet), so turn it off and wait for it to come back.
        { [ "$action" = clear ] && [ "$trusted" = no ]; } || { decision=leave; why="already handled this Wi-Fi"; } ;;
      offline)
        # Waiting for the exit node: switch over when it is back.
        [ "$action" = set ] || { decision=leave; why="still waiting for $exit_node"; } ;;
      unsure)
        decision=leave; why="Tailscale didn't confirm the change twice: leaving it to you on this Wi-Fi" ;;
      # failed / offlinefail: try again.
    esac
  fi
  # Left alone (your pick, or net-guard gave up here), but your exit node is selected and offline.
  if [ "$decision" = leave ] && { [ "$mode" = manual ] || [ "$mode" = unsure ]; } \
     && [ "$current" = "$node_ip" ] && [ "$online" != True ]; then
    decision=offwarn
  fi
fi

if [ -n "$DRY" ]; then
  state=offline; [ "$online" = True ] && state=online
  shown=$decision; { [ "$decision" = manual ] || [ "$decision" = offwarn ]; } && shown=leave
  echo "DRY $where exit-node-now=$current $exit_node=$state would=$shown${why:+ ($why)}"
  exit 0
fi

# Right before a change, read the Wi-Fi, then Tailscale, then the Wi-Fi once more. If anything it
# decided on moved in between (you picked a node, the node went offline, the Mac joined other
# Wi-Fi), change nothing now; the next run decides.
# The first Wi-Fi read (it asks arp and ipconfig, which can take a moment) comes before Tailscale,
# so a node you pick while the Wi-Fi is read is still seen. The last Wi-Fi read comes after it, so
# joining other Wi-Fi while Tailscale is slow to answer is seen too. The router hardware address
# is compared only when both reads have one: it often fills in just after joining.
# Last, your two settings files are compared with what this run decided on, so an edit (another
# exit_node, a newly trusted Wi-Fi) made while it decided changes nothing now; the next run uses it.
# Tailscale can't make a change only if the setting is still what was read, so a gap is left from
# the Tailscale read to the change: the last Wi-Fi read, the settings check and starting the change
# (about a tenth of a second here). A node picked in it can be replaced, and the pick sticks when
# made again. Reading Tailscale last instead would leave a Wi-Fi gap as long as Tailscale takes to
# answer (up to the timeout).
wifi_moved() {
  local wifi_now mac_now
  wifi_now=$(read_wifi; trust_of; printf '%s|%s|%s|%s|%s' "$onwifi" "$ssid" "$router" "$trusted" "$mac")
  mac_now=${wifi_now##*|}
  if [ "${wifi_now%|*}" != "$seen|$trusted" ] \
     || { [ -n "$mac_now" ] && [ -n "$seen_mac" ] && [ "$mac_now" != "$seen_mac" ]; }; then
    log "$where Wi-Fi changed while deciding: changing nothing this time"
    exit 0
  fi
}
recheck() {
  local before="$result $node_ip $online $current"
  wifi_moved
  ts_read
  if [ "$result $node_ip $online $current" != "$before" ]; then
    log "$where Tailscale changed while deciding (exit node now $current): changing nothing this time"
    exit 0
  fi
  wifi_moved
  local c t
  c=$(cat "$CONFIG" 2>/dev/null; printf x); t=$(cat "$TRUSTED" 2>/dev/null; printf x)
  if [ "${c%x}" != "$conf_text" ] || [ "${t%x}" != "$trusted_text" ]; then
    log "$where settings changed while deciding: changing nothing this time"
    exit 0
  fi
}
# took TARGET: after a change that failed or timed out, true if Tailscale now shows TARGET
# selected anyway (a change can land and still time out). Read in a subshell, so the values the
# run decided on are kept for the failure record.
took() { [ "$(ts_read "${2:-}"; printf '%s' "$current")" = "$1" ]; }
# landed TARGET: took, and after a change cut off by the timeout ($src 124), up to 3 more reads
# RETRY_GAP seconds apart. A change that lands a few seconds late is then recorded as landed, so a
# hand undo before the next run is seen as a hand change rather than taken for a change that never
# went through. All reads and waits share READBACK_MAX seconds, so a slow Tailscale can't hold the
# run (and its notification) open much past the change.
# The budget is kept on the Mac's monotonic clock (CLOCK_MONOTONIC: seconds since startup, the same
# in every process), so setting the Mac's clock back or forward mid-run can't stretch or cut it.
# Python's time.monotonic() is not used: in Apple's /usr/bin/python3 it starts near 0 in every process.
mono() { "$PY" -c 'import time; print("%.3f" % time.clock_gettime(time.CLOCK_MONOTONIC))'; }
landed() {
  local n end
  end=$("$PY" -c 'import sys, time; print("%.3f" % (time.clock_gettime(time.CLOCK_MONOTONIC) + float(sys.argv[1])))' "$READBACK_MAX")
  took "$1" "$end" && return 0
  [ "$src" = 124 ] || return 1
  for n in 1 2 3; do
    "$PY" -c 'import sys; sys.exit(0 if float(sys.argv[1]) + float(sys.argv[2]) < float(sys.argv[3]) else 1)' \
      "$(mono)" "$RETRY_GAP" "$end" || return 1
    sleep "$RETRY_GAP"; took "$1" "$end" && return 0
  done
  return 1
}
# carry: on the same Wi-Fi, keep a cut-off change that is still unresolved (not what Tailscale
# shows now) when saving a state that makes no change, starting its PENDING_MAX watch now.
carry() {
  pend=""; pat=0
  [ -n "$same" ] && [ -n "$pending" ] && [ "$pending" != "$current" ] && { pend=$pending; pat=$stamp; }
  return 0
}

# The warning for your exit node selected while offline is said once each time that starts. That it
# was said is kept in the state file (line 8), not read from the log, so another log line in between
# (Tailscale unreadable for a run) doesn't make it repeat. A line is logged when it ends.
offmsg="$exit_node is selected but offline: left as you have it"
case "$decision" in
  leave)
    if [ "$warned" = yes ]; then set_warned ""; log "$where $exit_node no longer selected-and-offline"; fi
    exit 0 ;;
  offwarn)
    if [ "$warned" != yes ]; then
      set_warned yes; log "$where $offmsg"
      notify "Net Guard" "$label: exit node $exit_node is selected but offline, so your internet may be cut. Turn it off in the Tailscale menu."
    fi
    exit 0 ;;
  manual)
    if [ "$trusted" = no ] && [ "$current" = none ]; then
      save manual "$current" "$stamp"; log "$where $why"
      notify "Net Guard" "$label: exit node turned off outside net-guard, NOT protected. Leaving it off on this Wi-Fi."
    elif [ "$current" = "$node_ip" ] && [ "$online" != True ]; then
      save manual "$current" "$stamp" "" 0 yes; log "$where $why"; log "$where $offmsg"
      notify "Net Guard" "$label: exit node $exit_node is selected but offline, so your internet may be cut. Turn it off in the Tailscale menu."
    else
      save manual "$current" "$stamp"; log "$where $why"
    fi ;;
  set)
    recheck
    limit "$TIMEOUT" "$TS" set --exit-node="$node_ip" >/dev/null 2>&1; src=$?
    if [ "$src" = 0 ] || landed "$node_ip"; then
      save done "$node_ip"; log "$where exit-node=$exit_node ($node_ip) on"
      notify "Net Guard" "$label: exit node $exit_node on"
    else
      log "$where FAILED to turn on exit node $exit_node"
      # Only a change cut off by the timeout can still go through; a refusal can't. A refusal
      # keeps an earlier cut-off change to the same target on this Wi-Fi: that one can still land.
      pend=""; [ "$src" = 124 ] && pend=$node_ip
      if [ -n "$pend" ] && [ -n "$same" ] && [ "$pending" = "$node_ip" ]; then
        # The second cut-off change to the same target on this Wi-Fi: it can't tell a hand undo
        # from a change that never went through, so it stops here rather than undo you again.
        clock; save unsure "$current" 0 "$pend" "$stamp"
        log "$where Tailscale didn't confirm turning on $exit_node twice: no more changes on this Wi-Fi"
        notify "Net Guard" "Tailscale didn't confirm turning on exit node $exit_node. Not trying again on this Wi-Fi: check the Tailscale menu."
        exit 1
      fi
      { [ -n "$same" ] && [ "$mode" = failed ]; } || notify "Net Guard" "Couldn't turn on exit node $exit_node. Check Tailscale."
      [ -z "$pend" ] && [ -n "$same" ] && [ "$pending" = "$node_ip" ] && pend=$pending
      save failed "$current" 0 "$pend"; exit 1
    fi ;;
  clear)
    recheck
    reason="trusted"; [ "$trusted" = no ] && reason="$exit_node offline"
    limit "$TIMEOUT" "$TS" set --exit-node= >/dev/null 2>&1; src=$?
    if [ "$src" = 0 ] || landed none; then
      if [ "$trusted" = yes ]; then
        save done none; log "$where exit node off"
        notify "Net Guard" "$label: trusted, exit node off"
      else
        save offline none; log "$where $reason: exit node off, not protected"
        notify "Net Guard" "$label: $exit_node is offline, NOT protected. Avoid logins here."
      fi
    else
      log "$where $reason: FAILED to turn exit node off"
      pend=""; [ "$src" = 124 ] && pend=none
      if [ -n "$pend" ] && [ -n "$same" ] && [ "$pending" = none ]; then
        # This notice already tells you to check the menu: the offline warning isn't sent again.
        w=""; [ "$current" = "$node_ip" ] && [ "$online" != True ] && w=yes
        clock; save unsure "$current" 0 "$pend" "$stamp" "$w"
        log "$where Tailscale didn't confirm turning off $exit_node twice: no more changes on this Wi-Fi"
        [ -n "$w" ] && log "$where $offmsg"
        notify "Net Guard" "Tailscale didn't confirm turning off exit node $exit_node. Not trying again on this Wi-Fi: check the Tailscale menu."
        exit 1
      fi
      { [ -n "$same" ] && { [ "$mode" = failed ] || [ "$mode" = offlinefail ]; }; } || \
        notify "Net Guard" "Couldn't turn off exit node $exit_node ($reason). Check Tailscale."
      [ -z "$pend" ] && [ -n "$same" ] && [ "$pending" = none ] && pend=none
      if [ "$trusted" = yes ]; then save failed "$current" 0 "$pend"; else save offlinefail "$current" 0 "$pend"; fi
      exit 1
    fi ;;
  wait)
    carry; save offline none 0 "$pend" "$pat"; log "$where $exit_node offline: not protected, will switch over when it is back"
    notify "Net Guard" "$label: $exit_node is offline, NOT protected. Avoid logins here." ;;
  keep)
    carry; save done "$current" 0 "$pend" "$pat"
    if [ "$current" = none ]; then log "$where exit node already off"
    elif [ "$current" = "$node_ip" ]; then log "$where exit-node=$exit_node already on"
    else log "$where another exit node ($current) is in use: left alone"; fi ;;
esac
exit 0
