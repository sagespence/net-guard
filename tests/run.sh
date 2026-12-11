#!/bin/bash
# tests/run.sh: runs net-guard.sh against a stand-in `tailscale`, `osascript`, `networksetup`,
# `ifconfig` and `ipconfig`, so no real setting changes. The stand-in tailscale keeps its own
# state (backend running or not, the machines in the tailnet, which exit node is selected) and
# `set --exit-node=` really changes that selection, so wrong transitions show up.
# Input: none (NET_GUARD_SCRIPT may name another copy of net-guard.sh to test; NET_GUARD_TEST_PYTHON,
#        for example /usr/bin/python3, makes net-guard and the stand-in tailscale use that python3
#        instead of the first one net-guard finds).
# Output: one line per case, a summary, exit 0 only if every case passed.
# Before trusting a pass it runs a copy of net-guard.sh with its trusted-list check broken; the
# suite must catch that copy, or the harness itself is broken and the run reports failure.

HERE="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="${NET_GUARD_SCRIPT:-$HERE/net-guard.sh}"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
pass=0; fail=0
HOME_IP=100.64.0.10; OTHER_IP=100.64.0.11

mkdir -p "$WORK/bin"
# Stand-in tailscale. State files in $WORK: backend (Running, Stopped, garbage, fail),
# prefs (fail, garbage, auto, or raw:<JSON> printed as is), set-hangs (hangs before changing anything),
# set-applies-hangs (changes the selection, then hangs), peers.json (list of machines), selected (the selected exit
# node), set-fails, flip (change the selection during a run), status-count, status-fail-at (status calls with these
# numbers fail, e.g. "3" or "3 4 5 6"), set-lands-at (a hanging set lands only at this status call),
# status-hangs-from (status calls from this number on hang), conf-edit-at ("N FILE TEXT": the Nth status
# call first writes TEXT to conf/FILE, as if you edited your settings while net-guard was deciding;
# conf-edit2-at, same format, a second file at the same call).
cat > "$WORK/bin/tailscale" <<'EOF'
#!/usr/bin/env python3
import sys, os, json
W = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
def path(n): return os.path.join(W, n)
def rd(n, d=""):
    try: return open(path(n)).read().strip()
    except FileNotFoundError: return d
open(path("becli"), "w").write(os.environ.get("TAILSCALE_BE_CLI", ""))
a = sys.argv[1:]
peers = json.loads(rd("peers.json", "[]"))
sel = rd("selected")  # an IP, "id:<ID>" (selected but not in the machine list), or nothing
if a[:1] == ["status"]:
    # flip "N VALUE": the Nth status call (from 1) first selects VALUE, as if you changed
    # the exit node while net-guard was deciding.
    n = int(rd("status-count", "0")) + 1; open(path("status-count"), "w").write(str(n))
    fl = rd("flip").split(" ", 1)
    if fl[0] == str(n):
        sel = fl[1] if len(fl) > 1 else ""
        open(path("selected"), "w").write(sel)
    for f in ("conf-edit-at", "conf-edit2-at"):
        ce = rd(f).split(" ", 2)
        if ce[0] == str(n) and len(ce) == 3:
            open(path(os.path.join("conf", ce[1])), "w").write(ce[2] + "\n")
    hf = rd("status-hangs-from")
    if hf and n >= int(hf):
        import time; time.sleep(20)
    if str(n) in rd("status-fail-at").split(): sys.exit(1)
    la = rd("set-lands-at").split(" ", 1)
    if la[0] == str(n):
        sel = la[1] if len(la) > 1 else ""
        open(path("selected"), "w").write(sel)
    b = rd("backend", "Running")
    if b == "fail": sys.exit(1)
    if b == "garbage": print("{not json"); sys.exit(0)
    out = {"BackendState": b, "Peer": {}}
    for i, p in enumerate(peers):
        p = dict(p); p["ExitNode"] = bool(sel) and sel in p.get("TailscaleIPs", [])
        out["Peer"]["k%d" % i] = p
    print(json.dumps(out))
elif a[:2] == ["debug", "prefs"]:
    pr = rd("prefs")
    if pr == "fail": sys.exit(1)
    if pr == "garbage": print("{not json"); sys.exit(0)
    if pr.startswith("raw:"): print(pr[4:]); sys.exit(0)
    out = {"ExitNodeID": "", "ExitNodeIP": ""}
    if sel.startswith("id:"): out["ExitNodeID"] = sel[3:]
    elif sel:
        owner = next((p for p in peers if sel in p.get("TailscaleIPs", [])), None)
        if owner: out["ExitNodeID"] = owner["ID"]
        else: out["ExitNodeIP"] = sel
    if pr == "auto": out["AutoExitNode"] = "any"
    print(json.dumps(out))
elif a[:1] == ["set"]:
    open(path("calls"), "a").write("set " + " ".join(a[1:]) + "\n")
    if os.path.exists(path("set-fails")): sys.exit(1)
    if os.path.exists(path("set-hangs")):
        import time; time.sleep(20)
    for x in a[1:]:
        if x.startswith("--exit-node="):
            open(path("selected"), "w").write(x.split("=", 1)[1])
    if os.path.exists(path("set-applies-hangs")):
        import time; time.sleep(8)
EOF
# Stand-in osascript: records every argument on its own line.
cat > "$WORK/bin/osascript" <<'EOF'
#!/bin/bash
W="$(dirname "$0")/.."
for a in "$@"; do printf '%s\n' "$a"; done >> "$W/notify"
[ -f "$W/notify-hangs" ] && /bin/sleep 20
exit 0
EOF
chmod +x "$WORK/bin/"*

# NET_GUARD_TEST_PYTHON: test with one python3 only (net-guard looks in a fixed list and takes the
# first; Apple's /usr/bin/python3 is last). A copy of net-guard.sh with that list replaced is tested.
if [ -n "${NET_GUARD_TEST_PYTHON:-}" ]; then
  [ -x "$NET_GUARD_TEST_PYTHON" ] || { echo "HARNESS BROKEN: $NET_GUARD_TEST_PYTHON not found"; exit 1; }
  sed "s#^for c in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do#for c in $NET_GUARD_TEST_PYTHON; do#" \
    "$SCRIPT" > "$WORK/forced.sh"
  if cmp -s "$SCRIPT" "$WORK/forced.sh"; then echo "HARNESS BROKEN: python3 list not found to replace"; exit 1; fi
  SCRIPT="$WORK/forced.sh"
  sed -i '' "1s|.*|#!$NET_GUARD_TEST_PYTHON|" "$WORK/bin/tailscale"
  echo "ok   python3 forced: $NET_GUARD_TEST_PYTHON ($("$NET_GUARD_TEST_PYTHON" -c 'import sys; print(sys.version.split()[0])'))"
fi
TPY="${NET_GUARD_TEST_PYTHON:-python3}"
# Stamps net-guard writes for its time limits: this startup's id and seconds on CLOCK_MONOTONIC.
BOOT=$(sysctl -n kern.bootsessionuuid)
mono_now() { "$TPY" -c 'import time; print(int(time.clock_gettime(time.CLOCK_MONOTONIC)))'; }
ago() { echo "$BOOT:$(( $(mono_now) - $1 ))"; }  # ago SECONDS: the stamp for that long ago

machine() {  # machine HOSTNAME DNSNAME IP online|offline [exit-node-option true|false]
  local on=false; [ "$4" = online ] && on=true
  printf '{"ID":"n%s","HostName":"%s","DNSName":"%s","TailscaleIPs":["%s","fd7a::%s"],"Online":%s,"ExitNodeOption":%s}' \
    "${3##*.}" "$1" "$2" "$3" "${3##*.}" "$on" "${5:-true}"
}
peers() {  # peers MACHINE...
  local list; list=$(IFS=,; echo "$*")
  echo "[$list]" > "$WORK/peers.json"
}
home() { machine home-box home-box.example.invalid. "$HOME_IP" "${1:-online}" "${2:-true}"; }
other() { machine other-box other-box.example.invalid. "$OTHER_IP" "${1:-online}"; }
select_node() { if [ -n "$1" ]; then echo "$1" > "$WORK/selected"; else rm -f "$WORK/selected"; fi; }

reset() {
  rm -rf "$WORK/clockback" "$WORK/shift"; rm -f "$WORK/calls" "$WORK/notify" "$WORK/set-fails" "$WORK/selected" "$WORK/backend" \
        "$WORK/becli" "$WORK/log" "$WORK/conf/last-wifi" "$WORK/prefs" "$WORK/flip" "$WORK/status-count" \
        "$WORK/set-hangs" "$WORK/notify-hangs" "$WORK/set-applies-hangs" "$WORK/status-fail-at" \
        "$WORK/arp-flip" "$WORK/arp-macs" "$WORK/set-lands-at" "$WORK/status-hangs-from" "$WORK/conf-edit-at" \
        "$WORK/read-edit" "$WORK/bin/date" "$WORK/bin/sysctl" "$WORK/conf-edit2-at"
  mkdir -p "$WORK/conf"
  echo "exit_node=home-box" > "$WORK/conf/config"
  printf 'Home Wi-Fi\n# Old Cafe\n' > "$WORK/conf/trusted.txt"
  peers "$(home)" "$(other)"
}

run() {  # run SSID ROUTER [ROUTER_MAC]  -> sets $rc, output in $WORK/out
  PATH="$WORK/bin:$PATH" NET_GUARD_TAILSCALE="$WORK/bin/tailscale" NET_GUARD_DIR="$WORK/conf" \
    NET_GUARD_LOG="$WORK/log" NET_GUARD_SSID="$1" NET_GUARD_ROUTER="$2" NET_GUARD_ROUTER_MAC="${3:-}" \
    NET_GUARD_TIMEOUT="${TO:-20}" NET_GUARD_RETRY_GAP="${GAP:-0}" NET_GUARD_READBACK="${RB:-}" \
    bash "$SCRIPT" > "$WORK/out" 2>&1
  rc=$?
}
dry() {  # dry SSID ROUTER [ROUTER_MAC]  -> output in $WORK/dry
  PATH="$WORK/bin:$PATH" NET_GUARD_TAILSCALE="$WORK/bin/tailscale" NET_GUARD_DIR="$WORK/conf" \
    NET_GUARD_LOG="$WORK/log" NET_GUARD_SSID="$1" NET_GUARD_ROUTER="$2" NET_GUARD_ROUTER_MAC="${3:-}" NET_GUARD_DRY=1 \
    bash "$SCRIPT" > "$WORK/dry" 2>&1
  rc=$?
}

calls() { [ -f "$WORK/calls" ] && tr '\n' ';' < "$WORK/calls"; }
sel() { cat "$WORK/selected" 2>/dev/null; }
count() { local n=0; [ -f "$2" ] && n=$(grep -c -- "$1" "$2"); echo "$n"; }

check() {  # check NAME GOT WANT
  if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "ok   $1"
  else fail=$((fail+1)); echo "FAIL $1: got [$2] want [$3]"; fi
}

# Planted case: a copy of net-guard.sh whose trusted-list check never matches. Run through
# the same harness, the trusted-Wi-Fi case must come out wrong on it.
if [ -z "$NET_GUARD_SCRIPT" ]; then
  BASE=$SCRIPT
  sed 's/grep -qxF -- "\$ssid" \&\& trusted=yes/grep -qxF -- "$ssid-broken" \&\& trusted=yes/' \
    "$BASE" > "$WORK/broken.sh"
  if cmp -s "$BASE" "$WORK/broken.sh"; then echo "HARNESS BROKEN: plant did not apply"; exit 1; fi
  SCRIPT="$WORK/broken.sh"; reset; select_node "$HOME_IP"; run "Home Wi-Fi" 192.168.1.1; SCRIPT=$BASE
  if [ "$(calls)" = "set --exit-node=;" ]; then echo "HARNESS BROKEN: broken copy was not caught"; exit 1; fi
  echo "ok   planted broken copy of net-guard.sh was caught"
fi

# --- trusted / untrusted ---
reset; select_node "$HOME_IP"; run "Home Wi-Fi" 192.168.1.1
check "trusted Wi-Fi turns your exit node off" "$(calls)|$(sel)" "set --exit-node=;|"
reset; run "Home Wi-Fi" 192.168.1.1
check "trusted Wi-Fi, exit node already off: no change" "$(calls)|$rc" "|0"
reset; select_node "$OTHER_IP"; run "Home Wi-Fi" 192.168.1.1
check "trusted Wi-Fi, another exit node you picked: left alone" "$(calls)|$(sel)" "|$OTHER_IP"

reset; run "Airport Free WiFi" 10.0.0.1
check "untrusted Wi-Fi turns exit node on, by IP" "$(calls)|$(sel)" "set --exit-node=$HOME_IP;|$HOME_IP"
run "Airport Free WiFi" 10.0.0.1
check "same Wi-Fi again does nothing" "$(calls)" "set --exit-node=$HOME_IP;"
select_node ""; run "Airport Free WiFi" 10.0.0.1; run "Airport Free WiFi" 10.0.0.1
check "turned off by hand: stays off on this Wi-Fi" "$(calls)|$(sel)" "set --exit-node=$HOME_IP;|"

reset; select_node "$OTHER_IP"; run "Airport Free WiFi" 10.0.0.1
check "untrusted Wi-Fi, another exit node already in use: left alone" "$(calls)|$(sel)" "|$OTHER_IP"

reset; run "Old Cafe" 10.0.0.1
check "commented-out name is not trusted" "$(sel)" "$HOME_IP"
reset; run "<redacted>" 10.0.0.1
check "hidden Wi-Fi name counts as untrusted" "$(sel)" "$HOME_IP"
reset; echo "@hotspot" >> "$WORK/conf/trusted.txt"; run "My iPhone" 172.20.10.1
check "hotspot router address is never trusted on its own" "$(sel)" "$HOME_IP"
reset; echo "@Home" >> "$WORK/conf/trusted.txt"; select_node "$HOME_IP"; run "@Home" 10.0.0.1
check "a trusted name starting with @ works" "$(sel)" ""

check "trusted.txt.example ships no active Wi-Fi names" \
  "$(grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$HERE/trusted.txt.example" | wc -l | tr -d ' ')" "0"

# --- exit node offline ---
reset; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "offline, not in use: never pointed at it, no change" "$(calls)|$(sel)" "|"
check "offline: warned not protected" "$(count "NOT protected" "$WORK/notify")" "1"
run "Airport Free WiFi" 10.0.0.1
check "still offline: warned only once" "$(count "NOT protected" "$WORK/notify")|$(calls)" "1|"
peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "back online: switches over" "$(calls)|$(sel)" "set --exit-node=$HOME_IP;|$HOME_IP"

reset; peers "$(home offline)" "$(other)"; select_node "$OTHER_IP"; run "Airport Free WiFi" 10.0.0.1
check "yours offline, another exit node in use: left alone" "$(calls)|$(sel)" "|$OTHER_IP"

reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"
run "Airport Free WiFi" 10.0.0.1
check "yours dies while in use: turned off" "$(calls)|$(sel)" "set --exit-node=$HOME_IP;set --exit-node=;|"
peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "and switched back once it returns" "$(sel)" "$HOME_IP"

reset; run "Airport Free WiFi" 10.0.0.1; select_node "$OTHER_IP"; peers "$(home offline)" "$(other)"
run "Airport Free WiFi" 10.0.0.1
check "you switched to another node, yours dies: yours not touched" "$(calls)|$(sel)" "set --exit-node=$HOME_IP;|$OTHER_IP"

reset; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
select_node "$OTHER_IP"; run "Airport Free WiFi" 10.0.0.1
peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "picked another node by hand while waiting: not overridden on recovery" "$(calls)|$(sel)" "|$OTHER_IP"

reset; select_node "$OTHER_IP"; run "Airport Free WiFi" 10.0.0.1; select_node "$HOME_IP"
run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "you picked yours by hand, it dies: your choice is left alone" "$(calls)|$(sel)" "|$HOME_IP"

# --- Tailscale not readable ---
reset; select_node "$HOME_IP"; echo garbage > "$WORK/backend"; run "Home Wi-Fi" 192.168.1.1
check "status unreadable: nothing changed, exit 0" "$(calls)|$rc|$(sel)" "|0|$HOME_IP"
reset; echo Stopped > "$WORK/backend"; run "Airport Free WiFi" 10.0.0.1
check "Tailscale stopped (old machine list still shown): nothing changed, no warning" "$(calls)|$(count NOT "$WORK/notify")" "|0"
for n in 1 2; do run "Airport Free WiFi" 10.0.0.1; done
check "Tailscale stopped: logged once" "$(count "not running" "$WORK/log")" "1"
rm "$WORK/backend"; select_node ""; run "Airport Free WiFi" 10.0.0.1
check "Tailscale back: decides then" "$(sel)" "$HOME_IP"
reset; echo fail > "$WORK/backend"; run "Airport Free WiFi" 10.0.0.1
check "status command fails: nothing changed" "$(calls)|$rc" "|0"
check "app binary run as CLI (TAILSCALE_BE_CLI=1)" "$(cat "$WORK/becli")" "1"

# --- finding the exit node ---
for v in "$HOME_IP" home-box.example.invalid home-box.example.invalid. HOME-BOX; do
  reset; echo "exit_node=$v" > "$WORK/conf/config"; run "Airport Free WiFi" 10.0.0.1
  check "exit_node=$v matches" "$(sel)" "$HOME_IP"
done
reset; peers "$(machine mac-mini box.example.invalid. "$HOME_IP" online)" "$(other)"
echo "exit_node=mac-mini" > "$WORK/conf/config"; run "Airport Free WiFi" 10.0.0.1
check "matched by OS hostname when the tailnet name differs" "$(sel)" "$HOME_IP"
reset; peers "$(machine ubuntu ubuntu.example.invalid. "$HOME_IP" online)" "$(machine ubuntu ubuntu-1.example.invalid. "$OTHER_IP" online)"
echo "exit_node=ubuntu" > "$WORK/conf/config"; run "Airport Free WiFi" 10.0.0.1
check "two machines with one hostname: the tailnet name wins" "$(sel)" "$HOME_IP"
reset; peers "$(machine box a.example.invalid. "$HOME_IP" online)" "$(machine box b.example.invalid. "$OTHER_IP" online)"
echo "exit_node=box" > "$WORK/conf/config"; run "Airport Free WiFi" 10.0.0.1
check "two equal matches: exit 2, nothing changed" "$rc|$(calls)" "2|"
reset; echo "exit_node=nosuch" > "$WORK/conf/config"; run "Airport Free WiFi" 10.0.0.1
check "not in tailnet: exit 2, says not found" "$rc|$(calls)|$(count "not found" "$WORK/out")" "2||1"
reset; peers "$(home online false)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "machine not offered as exit node: exit 2, nothing changed" "$rc|$(calls)" "2|"
reset; echo 'exit_node = "home-box"   # my box' > "$WORK/conf/config"; run "Airport Free WiFi" 10.0.0.1
check "comment and quotes in config are ignored" "$(sel)" "$HOME_IP"

# --- settings edits and leaving Wi-Fi ---
reset; run "Airport Free WiFi" 10.0.0.1; echo "Airport Free WiFi" >> "$WORK/conf/trusted.txt"
run "Airport Free WiFi" 10.0.0.1
check "editing trusted.txt applies on the same Wi-Fi" "$(sel)" ""
reset; run "Airport Free WiFi" 10.0.0.1; select_node ""; run "Airport Free WiFi" 10.0.0.1
run "" ""; run "Airport Free WiFi" 10.0.0.1
check "leave Wi-Fi and rejoin: decided fresh" "$(sel)|$(sed -n 2p "$WORK/conf/last-wifi" 2>/dev/null)" "$HOME_IP|done"
reset; run "" 192.168.1.1
check "not on Wi-Fi: nothing changed" "$rc|$(calls)" "0|"

# --- refusals ---
reset; touch "$WORK/set-fails"; run "Airport Free WiFi" 10.0.0.1
check "Tailscale refuses: exit code 1" "$rc" "1"
run "Airport Free WiFi" 10.0.0.1
check "after a refusal it tries again next run" "$(count set "$WORK/calls")" "2"
check "refusal notified only once" "$(count "Couldn't turn on" "$WORK/notify")" "1"
rm "$WORK/set-fails"; run "Airport Free WiFi" 10.0.0.1
check "...then once Tailscale accepts, it is on" "$(sel)" "$HOME_IP"

reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-fails"
for n in 1 2 3; do run "Airport Free WiFi" 10.0.0.1; done
check "dead node + Tailscale refuses: retries every run, exit 1" "$(grep -cx "set --exit-node=" "$WORK/calls")|$rc" "3|1"
check "dead node + Tailscale refuses: told once" "$(count "Couldn't turn off" "$WORK/notify")" "1"
rm "$WORK/set-fails"; run "Airport Free WiFi" 10.0.0.1
check "...then once accepted: off and warned not protected" "$(sel)|$(count "NOT protected" "$WORK/notify")" "|1"

# --- not set up ---
reset; echo "exit_node=my-exit-node" > "$WORK/conf/config"; run "Airport Free WiFi" 10.0.0.1
check "example config value: exit 2, nothing changed" "$rc|$(calls)" "2|"
reset; rm "$WORK/conf/config"; for n in 1 2 3; do run "Airport Free WiFi" 10.0.0.1; done
check "no config: exit 2, logged once" "$rc|$(calls)|$(count "doing nothing" "$WORK/log")" "2||1"

# --- dry run ---
reset; run "Airport Free WiFi" 10.0.0.1; rm -f "$WORK/calls" "$WORK/log"; before=$(cat "$WORK/conf/last-wifi")
dry "Airport Free WiFi" 10.0.0.1
check "dry run after a real run still prints its decision" "$(count '^DRY wifi=Airport Free WiFi .*would=leave (already handled this Wi-Fi)$' "$WORK/dry")" "1"
check "dry run changes nothing and logs nothing" "$(calls)|$([ -e "$WORK/log" ] && echo log)|$([ "$(cat "$WORK/conf/last-wifi")" = "$before" ] && echo same)" "||same"
reset; dry "Home Wi-Fi" 192.168.1.1
check "dry run on a fresh Wi-Fi prints the decision" "$(cat "$WORK/dry")" "DRY wifi=Home Wi-Fi router=192.168.1.1 trusted=yes exit-node-now=none home-box=online would=keep"
reset; rm "$WORK/conf/config"; dry "Home Wi-Fi" 192.168.1.1
check "dry run with no config: says why, writes no log" "$rc|$([ -e "$WORK/log" ] && echo log)|$(count "no exit_node" "$WORK/dry")" "2||1"
reset; dry "" ""
check "dry run off Wi-Fi says so" "$(cat "$WORK/dry")" "DRY not on Wi-Fi: nothing to do"

# --- hostile Wi-Fi names ---
reset; evil='Cafe" & (do shell script "touch /tmp/pwned") & "'
run "$evil" 10.0.0.1
check "Wi-Fi name reaches osascript only as an argument" "$(count 'do shell script' "$WORK/notify")|$(grep -cxF "$evil: exit node home-box on" "$WORK/notify")" "1|1"
check "notification script text is fixed" "$(count '^display notification (item 2 of argv)' "$WORK/notify")" "1"
reset; run "$(printf 'Cafe\033[2J\r2026-01-01 fake line')" 10.0.0.1
check "control characters in a Wi-Fi name never reach the log" "$(LC_ALL=C grep -c "$(printf '[\033\r]')" "$WORK/log")" "0"

# --- an exit node selected in Tailscale's settings but missing from its machine list ---
reset; select_node "id:nGONE"; run "Airport Free WiFi" 10.0.0.1
check "selected node missing from the machine list: not replaced" "$(calls)|$(sel)" "|id:nGONE"
reset; select_node "100.64.0.99"; run "Airport Free WiFi" 10.0.0.1
check "selected by IP, not in the machine list: not replaced" "$(calls)|$(sel)" "|100.64.0.99"
reset; select_node "id:nGONE"; run "Home Wi-Fi" 192.168.1.1
check "trusted Wi-Fi, selected node missing from the list: not turned off" "$(calls)|$(sel)" "|id:nGONE"
reset; echo auto > "$WORK/prefs"; run "Airport Free WiFi" 10.0.0.1
check "automatic exit node selection on: left alone" "$(calls)" ""
reset; echo fail > "$WORK/prefs"; for n in 1 2 3; do run "Airport Free WiFi" 10.0.0.1; done
check "Tailscale settings unreadable: nothing changed, told once" \
  "$(calls)|$rc|$(count "Can't read Tailscale's exit node setting" "$WORK/notify")" "|0|1"
reset; echo garbage > "$WORK/prefs"; run "Airport Free WiFi" 10.0.0.1
check "Tailscale settings garbled: nothing changed" "$(calls)" ""
reset; select_node "$HOME_IP"; echo auto > "$WORK/prefs"; run "Home Wi-Fi" 192.168.1.1
check "automatic mode picked your node, trusted Wi-Fi: not turned off" "$(calls)|$(sel)" "|$HOME_IP"
reset; select_node "$HOME_IP"; echo auto > "$WORK/prefs"; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "automatic mode picked your node, it goes offline: not turned off" "$(calls)|$(sel)" "|$HOME_IP"
for p in '{}' '{"ExitNodeID":""}' '{"ExitNodeIP":""}' '{"ExitNodeID":"","ExitNodeIP":"not-an-ip"}' '{"ExitNodeID":3,"ExitNodeIP":""}' \
         '{"ExitNodeID":"","ExitNodeIP":"100.64.0.10/garbage"}'; do
  reset; echo "raw:$p" > "$WORK/prefs"; run "Airport Free WiFi" 10.0.0.1
  check "Tailscale settings in an unknown shape ($p): nothing changed, told" \
    "$(calls)|$rc|$(count "Can't read Tailscale's exit node setting" "$WORK/notify")" "|0|1"
done
reset; echo 'raw:{"ExitNodeID":"","ExitNodeIP":"","Other":1}' > "$WORK/prefs"; run "Airport Free WiFi" 10.0.0.1
check "Tailscale settings in the known shape, nothing selected: turned on" "$(sel)" "$HOME_IP"

# --- a hand change stays with one Wi-Fi connection ---
R1=aa:bb:cc:00:00:01; R2=aa:bb:cc:00:00:02
reset; run "<redacted>" 192.168.1.1 $R1; select_node ""; run "<redacted>" 192.168.1.1 $R1
run "<redacted>" 192.168.1.1 $R1
check "hand change on hidden Wi-Fi: kept while the router stays the same" "$(calls)|$(sel)" "set --exit-node=$HOME_IP;|"
run "<redacted>" 192.168.1.1 $R2
check "...and not carried to another hidden Wi-Fi with the same router address" "$(sel)" "$HOME_IP"
reset; run "Airport Free WiFi" 10.0.0.1 AA:BB:CC:00:00:01; select_node ""; run "Airport Free WiFi" 10.0.0.1 $R1
run "Airport Free WiFi" 10.0.0.1 $R1
check "router hardware address case doesn't matter" "$(sel)" ""
age_manual() { sed -i '' "5s/.*/$(ago 3601)/" "$WORK/conf/last-wifi"; }
reset; run "<redacted>" 192.168.1.1; select_node ""; run "<redacted>" 192.168.1.1; run "<redacted>" 192.168.1.1
check "router hardware unreadable: hand change kept for now" "$(sel)" ""
age_manual; run "<redacted>" 192.168.1.1
check "...but at most an hour on untrusted Wi-Fi, then decided fresh" "$(sel)|$(sed -n 2p "$WORK/conf/last-wifi")" "$HOME_IP|done"
reset; run "Home Wi-Fi" 192.168.1.1; select_node "$HOME_IP"; run "Home Wi-Fi" 192.168.1.1; age_manual
run "Home Wi-Fi" 192.168.1.1
check "trusted Wi-Fi, you turned yours on by hand: never timed out" "$(calls)|$(sel)" "|$HOME_IP"
reset; run "<redacted>" 192.168.1.1 $R1; select_node ""; run "<redacted>" 192.168.1.1 $R1; age_manual
run "<redacted>" 192.168.1.1 $R1
check "hidden Wi-Fi, router hardware readable: hand change also lasts at most an hour" "$(sel)|$(sed -n 2p "$WORK/conf/last-wifi")" "$HOME_IP|done"
reset; run "Airport Free WiFi" 10.0.0.1 $R1; select_node ""; run "Airport Free WiFi" 10.0.0.1 $R1; age_manual
run "Airport Free WiFi" 10.0.0.1 $R1
check "named Wi-Fi, router hardware readable: hand change kept past an hour" "$(calls)|$(sel)" "set --exit-node=$HOME_IP;|"

# --- Tailscale changes while net-guard decides ---
reset; echo "2 $OTHER_IP" > "$WORK/flip"; run "Airport Free WiFi" 10.0.0.1
check "you pick another node while it decides: not overridden" "$(calls)|$(sel)|$rc" "|$OTHER_IP|0"
run "Airport Free WiFi" 10.0.0.1
check "...and the next run leaves your pick alone" "$(calls)|$(sel)" "|$OTHER_IP"
reset; select_node "$HOME_IP"; echo "2 $OTHER_IP" > "$WORK/flip"; run "Home Wi-Fi" 192.168.1.1
check "trusted Wi-Fi, you switch nodes while it decides: not turned off" "$(calls)|$(sel)" "|$OTHER_IP"

# --- the dry run prints the final decision ---
reset; run "Airport Free WiFi" 10.0.0.1; select_node ""; dry "Airport Free WiFi" 10.0.0.1
check "dry run after a hand change: says it leaves it" "$(count 'would=leave (exit node changed by hand' "$WORK/dry")" "1"
run "Airport Free WiFi" 10.0.0.1; dry "Airport Free WiFi" 10.0.0.1
check "dry run once hands-off is recorded: says leave, not set" "$(count 'would=leave (you changed the exit node by hand on this Wi-Fi)$' "$WORK/dry")|$(calls)" "1|set --exit-node=$HOME_IP;"
reset; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1; peers "$(home)" "$(other)"
dry "Airport Free WiFi" 10.0.0.1; d=$(cat "$WORK/dry"); run "Airport Free WiFi" 10.0.0.1
check "dry run while waiting, node back: says set, and the real run sets" \
  "$d|$(sel)" "DRY wifi=Airport Free WiFi router=10.0.0.1 trusted=no exit-node-now=none home-box=online would=set|$HOME_IP"
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; dry "Airport Free WiFi" 10.0.0.1
check "dry run, node died while in use: says clear" "$(count 'would=clear$' "$WORK/dry")" "1"

# --- telling you when it stops protecting ---
reset; echo "exit_node=nosuch" > "$WORK/conf/config"; for n in 1 2 3; do run "Airport Free WiFi" 10.0.0.1; done
check "exit node not found later on: told once" "$(count "Can't manage your exit node" "$WORK/notify")" "1"
reset; peers "$(home online false)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "exit node no longer offered: told" "$(count "Can't manage your exit node" "$WORK/notify")" "1"
reset; run "Airport Free WiFi" 10.0.0.1; select_node ""; run "Airport Free WiFi" 10.0.0.1; run "Airport Free WiFi" 10.0.0.1
check "turned off outside net-guard on untrusted Wi-Fi: told once" "$(count "turned off outside net-guard" "$WORK/notify")" "1"
reset; run "Home Wi-Fi" 192.168.1.1; select_node "$HOME_IP"; run "Home Wi-Fi" 192.168.1.1
check "turned on by hand on trusted Wi-Fi: no warning" "$(count "outside net-guard" "$WORK/notify")" "0"
reset; echo "exit_node=nosuch" > "$WORK/conf/config"; run "Airport Free WiFi" 10.0.0.1
check "exit node not found: says how to get the internet back" "$(count "If your internet stops, turn the exit node off in the Tailscale menu" "$WORK/notify")" "1"
reset; peers "$(home online false)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "exit node no longer offered: says how to get the internet back" "$(count "If your internet stops, turn the exit node off in the Tailscale menu" "$WORK/notify")" "1"

# --- a hung Tailscale or notification call is stopped ---
# The stand-in set and osascript hang 20 seconds; a correct run stops at the 1-second timeout and
# took up to 6 seconds with four suites running at once on /usr/bin/python3, so the bar is 10.
reset; touch "$WORK/set-hangs"; SECONDS=0; TO=1 run "Airport Free WiFi" 10.0.0.1; t=$SECONDS
check "tailscale set hangs: stopped after the timeout, counted as refused" "$rc|$([ "$t" -lt 10 ] && echo quick)|$(count "FAILED to turn on" "$WORK/log")" "1|quick|1"
reset; select_node "$HOME_IP"; touch "$WORK/set-hangs"; SECONDS=0; TO=1 run "Home Wi-Fi" 192.168.1.1; t=$SECONDS
check "tailscale set (off) hangs: stopped after the timeout" "$rc|$([ "$t" -lt 10 ] && echo quick)" "1|quick"
reset; touch "$WORK/notify-hangs"; SECONDS=0; TO=1 run "Airport Free WiFi" 10.0.0.1; t=$SECONDS
check "notification hangs: stopped after the timeout, exit node still on" "$rc|$([ "$t" -lt 10 ] && echo quick)|$(sel)" "0|quick|$HOME_IP"

# --- a change that lands but times out ---
# Tailscale can apply a change and still not answer in time. That must not be read as a hand change.
reset; touch "$WORK/set-applies-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1
check "set lands then times out: seen as on, not reported as failed" \
  "$rc|$(sel)|$(count "Couldn't turn on" "$WORK/notify")|$(sed -n 2p "$WORK/conf/last-wifi")" "0|$HOME_IP|0|done"
rm "$WORK/set-applies-hangs"; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "...and when that node later dies, it is turned off" "$(sel)" ""
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-applies-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1
check "dead node, off lands then times out: seen as off, warned not protected" \
  "$rc|$(sel)|$(count "Couldn't turn off" "$WORK/notify")|$(count "NOT protected" "$WORK/notify")" "0||0|1"
rm "$WORK/set-applies-hangs"; peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "...and switched back once it returns" "$(sel)" "$HOME_IP"
# Same, but Tailscale can't be read for any read-back after the timeout (status calls 3 to 6 of
# the run fail), so the run records a failure; the next run must not take the landed change for a
# hand change.
reset; touch "$WORK/set-applies-hangs"; echo "3 4 5 6" > "$WORK/status-fail-at"; TO=1 run "Airport Free WiFi" 10.0.0.1
rc1=$rc; rm "$WORK/set-applies-hangs"; run "Airport Free WiFi" 10.0.0.1
peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "set lands, times out, unreadable after: next run picks it up, dead node later turned off" \
  "$rc1|$(sel)|$(count "changed by hand" "$WORK/log")" "1||0"
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-applies-hangs"
echo "5 6 7 8" > "$WORK/status-fail-at"; TO=1 run "Airport Free WiFi" 10.0.0.1; rc1=$rc
rm "$WORK/set-applies-hangs"; peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "off lands, times out, unreadable after: node back, switched back on" \
  "$rc1|$(sel)|$(count "changed by hand" "$WORK/log")" "1|$HOME_IP|0"
reset; touch "$WORK/set-applies-hangs"; echo "3 4 5 6" > "$WORK/status-fail-at"; TO=1 run "Airport Free WiFi" 10.0.0.1
rm "$WORK/set-applies-hangs"; run "Airport Free WiFi" 10.0.0.1; select_node ""; run "Airport Free WiFi" 10.0.0.1
run "Airport Free WiFi" 10.0.0.1
check "set lands late and is picked up, then you turn it off by hand: left off" \
  "$(sel)|$(sed -n 2p "$WORK/conf/last-wifi")|$(count "went through" "$WORK/log")" "|manual|1"

# --- addresses compared as addresses ---
reset; echo "exit_node=FD7A:0:0:0:0:0:0:10" > "$WORK/conf/config"; run "Airport Free WiFi" 10.0.0.1
check "exit_node as a long-form IPv6 address matches" "$(sel)" "$HOME_IP"

# --- the installer checks the same python3 list as the LaunchAgent ---
pylist() { grep -o 'for c in /opt/homebrew/bin/python3[^;]*' "$1"; }
check "install.sh and net-guard.sh look for python3 in the same places" \
  "$(pylist "$HERE/install.sh")|$(grep -c 'command -v python3' "$HERE/install.sh" "$HERE/net-guard.sh" | cut -d: -f2 | tr '\n' ' ')" \
  "$(pylist "$HERE/net-guard.sh")|0 0 "

# --- install.sh and uninstall.sh, in a throwaway home folder with a stand-in launchctl ---
# Nothing here touches your real LaunchAgents: HOME is a temp folder, and the suite stops if
# the stand-in launchctl isn't the one the scripts would run.
IB="$WORK/ibin"; LC="$WORK/lc"; mkdir -p "$IB"
cat > "$IB/launchctl" <<'EOF'
#!/bin/bash
# Stand-in launchctl. Files in $LC: loaded (the job is loaded), print-error (launchd can't be
# asked), bootstrap-fails (how many bootstrap calls fail before one works), calls (a log),
# bootout-writes (on bootout, copied over the last-Wi-Fi record, as if the running copy wrote it
# just before it was unloaded), bootout-removes (on bootout, the record is removed).
LC="$(dirname "$0")/../lc"; echo "$*" >> "$LC/calls"
case "$1" in
  print)
    case "$2" in */*/*) ;; *) exit 0 ;; esac
    if [ -f "$LC/print-error" ]; then  # optional content: EXIT-CODE MESSAGE
      read -r prc pmsg < "$LC/print-error"; echo "${pmsg:-Operation not permitted}" >&2; exit "${prc:-1}"
    fi
    [ -f "$LC/loaded" ] && exit 0
    echo "Could not find service \"local.net-guard\" in domain" >&2; exit 113 ;;
  bootout)
    if [ -f "$LC/bootout-writes" ]; then
      mkdir -p "$LC/../ihome/.config/net-guard"; rm -f "$LC/../ihome/.config/net-guard/last-wifi"
      cp "$LC/bootout-writes" "$LC/../ihome/.config/net-guard/last-wifi"
    fi
    [ -f "$LC/bootout-removes" ] && rm -f "$LC/../ihome/.config/net-guard/last-wifi"
    rm -f "$LC/loaded"; exit 0 ;;
  bootstrap)
    n=$(cat "$LC/bootstrap-fails" 2>/dev/null || echo 0)
    if [ "$n" -gt 0 ]; then echo $((n - 1)) > "$LC/bootstrap-fails"; echo "Bootstrap failed: 5" >&2; exit 5; fi
    cp "$3" "$LC/running-plist"; touch "$LC/loaded"; exit 0 ;;
esac
EOF
printf '#!/bin/bash\nexit 0\n' > "$IB/sleep"
# Stand-in osascript for the installer's test notification: records its arguments in $LC.
printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> "$(dirname "$0")/../lc/notify"\n' > "$IB/osascript"
chmod +x "$IB/launchctl" "$IB/sleep" "$IB/osascript"
IPATH="$IB:/usr/bin:/bin:/usr/sbin:/sbin"
if [ "$(PATH="$IPATH" command -v launchctl)" != "$IB/launchctl" ] \
   || [ "$(PATH="$IPATH" command -v osascript)" != "$IB/osascript" ] \
   || grep -q '/launchctl' "$HERE/install.sh" "$HERE/uninstall.sh" || grep -q '/osascript' "$HERE/install.sh"; then
  echo "HARNESS BROKEN: install tests would not use the stand-in launchctl and osascript"; exit 1
fi
ireset() { rm -rf "$WORK/ihome" "$LC"; mkdir -p "$WORK/ihome" "$LC"; }
irun() {  # irun install|uninstall  -> $rc, output in $WORK/iout (no terminal: stdin is /dev/null)
  HOME="$WORK/ihome" PATH="$IPATH" bash "$HERE/$1.sh" < /dev/null > "$WORK/iout" 2>&1; rc=$?
}
# itty ANSWER: install on a terminal (script(1) gives it one) that types ANSWER and Return.
itty() {
  { printf '%s\n' "$1"; /bin/sleep 4; } | HOME="$WORK/ihome" PATH="$IPATH" script -q /dev/null bash "$HERE/install.sh" > "$WORK/iout" 2>&1
  rc=$?
}
# itty_int ANSWER: the same, then Ctrl-C (typed on that terminal, so the installer gets SIGINT) once the
# stand-in launchctl has unloaded the running copy (up to 20 s), plus 1 s so the second question is up.
# SIGINT is set back to its default first (perl, before exec): a suite run in the background starts with
# SIGINT ignored, bash can't trap a signal ignored on entry, and a user's Terminal doesn't ignore it.
itty_int() {
  { printf '%s\n' "$1"
    for w in $(seq 1 200); do grep -q '^bootout' "$LC/calls" 2>/dev/null && break; /bin/sleep 0.1; done
    /bin/sleep 1; printf '\003'; /bin/sleep 3; } \
    | HOME="$WORK/ihome" PATH="$IPATH" script -q /dev/null /usr/bin/perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' \
      bash "$HERE/install.sh" > "$WORK/iout" 2>&1
  rc=$?
}
IBIN="$WORK/ihome/.local/bin/net-guard.sh"; IPLIST="$WORK/ihome/Library/LaunchAgents/local.net-guard.plist"
if [ "$(uname)" = Darwin ] && [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
  ireset; irun install
  check "install: installs and loads" "$rc|$([ -x "$IBIN" ] && echo bin)|$([ -f "$LC/loaded" ] && echo loaded)" "0|bin|loaded"
  for w in 1 2 3 4 5 6 7 8 9 10; do [ -s "$LC/notify" ] && break; sleep 0.5; done  # sent in the background
  check "install: sends a test notification and says where to allow it" \
    "$(count '^display notification' "$LC/notify")|$(count 'Script Editor in System Settings > Notifications' "$WORK/iout")" "1|1"
  check "install: the test notification claims only that scripts may notify" \
    "$(count 'If you see this, notifications from scripts are allowed\.' "$LC/notify")|$(count 'warnings will show' "$LC/notify")" "1|0"
  echo "old copy" > "$IBIN"; cp "$IPLIST" "$WORK/old.plist"; echo 3 > "$LC/bootstrap-fails"; : > "$LC/calls"
  irun install
  check "install: new copy won't load: previous copy back and running, says so" \
    "$rc|$(cat "$IBIN")|$([ -f "$LC/loaded" ] && echo loaded)|$(count 'back and running' "$WORK/iout")" "1|old copy|loaded|1"
  chmod 555 "$WORK/ihome/.local/bin"; : > "$LC/calls"
  irun install; chmod 755 "$WORK/ihome/.local/bin"
  check "install: can't write the script after unloading: rolled back and running again" \
    "$rc|$(cat "$IBIN")|$([ -f "$LC/loaded" ] && echo loaded)|$(count 'could not copy' "$WORK/iout")|$(count 'back and running' "$WORK/iout")" \
    "1|old copy|loaded|1|1"
  ireset; echo 3 > "$LC/bootstrap-fails"; irun install
  check "install: fresh install won't load: nothing left behind" \
    "$rc|$([ -e "$IBIN" ] && echo bin)$([ -e "$IPLIST" ] && echo plist)|$(count 'nothing is running now' "$WORK/iout")" "1||1"
  ireset; irun install; echo "old copy" > "$IBIN"; touch "$LC/print-error"; : > "$LC/calls"; irun install
  check "install: launchd can't say whether it is loaded: stops, nothing changed" \
    "$rc|$(cat "$IBIN")|$([ -f "$LC/loaded" ] && echo loaded)|$(count bootout "$LC/calls")|$(count 'could not tell' "$WORK/iout")" \
    "1|old copy|loaded|0|1"
  # Sol round 12, BLOCKER 2: a record from an early version (one checksum of both files joined) can
  # keep a hand pick that a line moved between config and trusted.txt made stale. The installer asks;
  # no answer decides from the settings (the record is set aside). Sol round 13 and 14: with no
  # terminal it stops before unloading, nothing changed (keeping or undoing a hand pick is the user's).
  rm "$LC/print-error"; ISTATE="$WORK/ihome/.config/net-guard/last-wifi"
  OLDREC='Home Wi-Fi|192.168.1.1|2440996494'
  ireset; irun install; echo "old copy" > "$IBIN"; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"
  before=$(cksum < "$ISTATE"); : > "$LC/calls"; irun install
  check "install: record from an early version, no terminal: stops before unloading, nothing changed, says to use Terminal" \
    "$rc|$(cat "$IBIN")|$([ "$(cksum < "$ISTATE" 2>/dev/null)" = "$before" ] && echo same)|$(count 'Run install.sh in Terminal' "$WORK/iout")|$(count bootout "$LC/calls")|$([ -f "$LC/loaded" ] && echo loaded)" \
    "1|old copy|same|1|0|loaded"
  ireset; mkdir -p "$(dirname "$ISTATE")"; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"
  before=$(cksum < "$ISTATE"); itty k
  check "install: record from an early version, answered k: kept as it was" \
    "$rc|$([ "$(cksum < "$ISTATE" 2>/dev/null)" = "$before" ] && echo same)|$(count 'Home Wi-Fi' "$WORK/iout")|$(count 'Keeping it' "$WORK/iout")|$([ -f "$LC/loaded" ] && echo loaded)" \
    "0|same|1|1|loaded"
  ireset; mkdir -p "$(dirname "$ISTATE")"; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"; itty ""
  check "install: record from an early version, Return with no answer: decides from the settings" \
    "$rc|$([ -e "$ISTATE" ] && echo state)|$(count 'decide from your settings now (d)' "$WORK/iout")" "0||1"
  # Sol round 13, FIX: the answer must apply to the record shown. The running copy writes a new
  # record just before it is unloaded: asked again (terminal), or everything put back (no terminal).
  NEWREC='Cafe Wi-Fi|10.0.0.1|1234567890'
  ireset; irun install; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"
  printf '%s\nmanual\nnone\n\n7\n\n0\n' "$NEWREC" > "$LC/bootout-writes"; itty $'k\nd'
  check "install: record replaced after k, before set-aside: asked again, d sets the new one aside" \
    "$rc|$(count 'Asking again' "$WORK/iout")|$(count 'Cafe Wi-Fi' "$WORK/iout")|$([ -e "$ISTATE" ] && echo state)|$([ -f "$LC/loaded" ] && echo loaded)" \
    "0|1|1||loaded"
  # Opus round 14, NOTE 1: the other order. A d at the first ask must not carry over a k at the second.
  ireset; irun install; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"
  printf '%s\nmanual\nnone\n\n7\n\n0\n' "$NEWREC" > "$LC/bootout-writes"; before=$(cksum < "$LC/bootout-writes"); itty $'d\nk'
  check "install: d first, record replaced, k the second time: the new record is kept, not set aside" \
    "$rc|$(count 'Asking again' "$WORK/iout")|$([ "$(cksum < "$ISTATE" 2>/dev/null)" = "$before" ] && echo same)|$([ -f "$LC/loaded" ] && echo loaded)" \
    "0|1|same|loaded"
  # Sol round 14, BLOCKER 1: Ctrl-C at the second ask (after unloading) put nothing back, so net-guard
  # stayed unloaded until the next login. Now it puts the previous install back and running.
  ireset; irun install; echo "old copy" > "$IBIN"; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"; : > "$LC/calls"
  printf '%s\nmanual\nnone\n\n7\n\n0\n' "$NEWREC" > "$LC/bootout-writes"; before=$(cksum < "$LC/bootout-writes"); itty_int k
  check "install: Ctrl-C at the second ask: previous install back and running, record left as written" \
    "$rc|$(cat "$IBIN")|$([ -f "$LC/loaded" ] && echo loaded)|$(count 'back and running' "$WORK/iout")|$(count 'interrupted' "$WORK/iout")|$([ "$(cksum < "$ISTATE" 2>/dev/null)" = "$before" ] && echo same)" \
    "1|old copy|loaded|1|1|same"
  # Opus round 14, NOTE 3: the record can't be copied at the second ask (the copy made at the first is
  # read-only): after unloading that goes through rollback, so the previous install is back and running.
  ireset; irun install; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"; chmod 444 "$ISTATE"
  printf '%s\nmanual\nnone\n\n7\n\n0\n' "$NEWREC" > "$LC/bootout-writes"; itty k
  check "install: record can't be copied at the second ask: previous install back and running" \
    "$rc|$(count 'could not read' "$WORK/iout")|$(count 'back and running' "$WORK/iout")|$([ -f "$LC/loaded" ] && echo loaded)" "1|1|1|loaded"
  # No terminal, no record at the check, one written while installing: no answer for it, everything put back.
  ireset; irun install
  printf '%s\nmanual\nnone\n\n7\n\n0\n' "$NEWREC" > "$LC/bootout-writes"; before=$(cksum < "$LC/bootout-writes")
  irun install
  check "install: record written while installing, no terminal: previous install back, record left, says so" \
    "$rc|$([ "$(cksum < "$ISTATE" 2>/dev/null)" = "$before" ] && echo same)|$(count 'changed while installing' "$WORK/iout")|$(count 'back and running' "$WORK/iout")" \
    "1|same|1|1"
  # No record at the check, one written just before unloading: asked about it then.
  ireset; irun install; printf '%s\nmanual\nnone\n\n7\n\n0\n' "$NEWREC" > "$LC/bootout-writes"; itty d
  check "install: record written after the check, before unloading: asked about it (not 'again'), d sets it aside" \
    "$rc|$(count 'Asking about it' "$WORK/iout")|$(count 'Asking again' "$WORK/iout")|$([ -e "$ISTATE" ] && echo state)|$([ -f "$LC/loaded" ] && echo loaded)" "0|1|0||loaded"
  # Control: the same bytes written again on unloading are the record shown: not asked again, kept.
  ireset; irun install; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"; cp "$ISTATE" "$LC/bootout-writes"
  before=$(cksum < "$ISTATE"); itty k
  check "install: same record written again on unloading: not asked again, kept" \
    "$rc|$(count 'Asking again' "$WORK/iout")|$([ "$(cksum < "$ISTATE" 2>/dev/null)" = "$before" ] && echo same)" "0|0|same"
  check "install: k says how long a kept hand pick lasts where it has a time limit, and when it ends at once" \
    "$(count 'lasts an hour, from the first check' "$WORK/iout")|$(count "ends at that check, if the Mac's clock can't be read" "$WORK/iout")" "1|1"
  # The record shown is gone after unloading: nothing to keep or set aside, the install goes on.
  ireset; irun install; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"; touch "$LC/bootout-removes"; itty d
  check "install: record gone after unloading: installed, nothing set aside, no question again" \
    "$rc|$([ -e "$ISTATE" ] && echo state)|$(count 'Asking' "$WORK/iout")|$(count 'changed while installing' "$WORK/iout")|$([ -f "$LC/loaded" ] && echo loaded)" "0||0|0|loaded"
  rm -f "$LC/bootout-writes" "$LC/bootout-removes"
  # Decided, but the new copy won't load: the record is put back with the previous install.
  ireset; irun install; echo "old copy" > "$IBIN"; printf '%s\nmanual\nnone\n\n5\n\n0\n' "$OLDREC" > "$ISTATE"
  before=$(cksum < "$ISTATE"); echo 3 > "$LC/bootstrap-fails"; itty d
  check "install: record set aside, new copy won't load: record put back with the previous install" \
    "$rc|$(cat "$IBIN")|$([ "$(cksum < "$ISTATE" 2>/dev/null)" = "$before" ] && echo same)|$(count 'back and running' "$WORK/iout")" \
    "1|old copy|same|1"
  # A record in the current form: no question, left as it is.
  ireset; mkdir -p "$(dirname "$ISTATE")"; printf 'Home Wi-Fi|192.168.1.1|config:1.2;trusted:3.4\nmanual\nnone\n\n5\n\n0\n\n' > "$ISTATE"
  before=$(cksum < "$ISTATE"); irun install
  check "install: record in the current form: no question, left as it is" \
    "$rc|$([ "$(cksum < "$ISTATE" 2>/dev/null)" = "$before" ] && echo same)|$(count 'earlier version' "$WORK/iout")" "0|same|0"
  touch "$LC/print-error"
  rm "$LC/print-error"; ireset; irun install; echo "113 Could not find domain" > "$LC/print-error"; irun uninstall
  check "uninstall: exit 113 without 'Could not find service': nothing removed" \
    "$rc|$([ -e "$IBIN" ] && echo bin)$([ -e "$IPLIST" ] && echo plist)" "1|binplist"
  rm "$LC/print-error"; ireset; irun install; touch "$LC/print-error"; irun uninstall
  check "uninstall: launchd can't be asked: nothing removed" "$rc|$([ -e "$IBIN" ] && echo bin)$([ -e "$IPLIST" ] && echo plist)" "1|binplist"
  rm "$LC/print-error"; irun uninstall
  check "uninstall: unloads and removes" "$rc|$([ -e "$IBIN" ] && echo bin)$([ -e "$IPLIST" ] && echo plist)|$([ -f "$LC/loaded" ] && echo loaded)" "0||"
  ireset; mkdir -p "$(dirname "$IBIN")"; echo x > "$IBIN"; irun uninstall
  check "uninstall: not loaded (service not found): removes the files" "$rc|$([ -e "$IBIN" ] && echo bin)" "0|"
else
  echo "skip install/uninstall cases (need macOS with the Tailscale app in /Applications)"
fi

# --- real reading path: stand-in networksetup, ifconfig and ipconfig ---
# read-edit "N FILE TEXT": the Nth Wi-Fi name read first writes TEXT to conf/FILE, as if you edited
# your settings while net-guard was reading the Wi-Fi (after it read your settings).
real_run() {  # real_run WIFI_STATUS(active|inactive|none) SSID(or NOLINE) ROUTER [SSID_FROM_READ_N]; N=${SSID2_FROM:-2}
  printf '%s' "$2" > "$WORK/ssid1"; rm -f "$WORK/ssid2" "$WORK/reads" "$WORK/arpargs" "$WORK/arpcount"
  echo "${SSID2_FROM:-2}" > "$WORK/ssid2from"
  [ -n "${4+x}" ] && printf '%s' "$4" > "$WORK/ssid2"
  cat > "$WORK/bin/networksetup" <<NS
#!/bin/bash
printf 'Hardware Port: Ethernet\nDevice: en0\nEthernet Address: x\n\n'
[ "$1" = none ] || printf 'Hardware Port: Wi-Fi\nDevice: en1\nEthernet Address: x\n'
NS
  cat > "$WORK/bin/ifconfig" <<IFC
#!/bin/bash
[ "\$1" = en0 ] && { echo "en0: flags=8863"; echo "	status: active"; exit 0; }
[ "\$1" = en1 ] && { echo "en1: flags=8863"; echo "	status: $1"; exit 0; }
IFC
  cat > "$WORK/bin/ipconfig" <<IPC
#!/bin/bash
W="\$(dirname "\$0")/.."
if [ "\$1" = getsummary ] && [ "\$2" = en1 ]; then
  n=\$(( \$(cat "\$W/reads" 2>/dev/null || echo 0) + 1 )); echo \$n > "\$W/reads"
  if [ -f "\$W/read-edit" ]; then
    read -r en ef et < "\$W/read-edit"; [ "\$en" = "\$n" ] && printf '%s\n' "\$et" > "\$W/conf/\$ef"
  fi
  s=\$(cat "\$W/ssid1"); [ "\$n" -ge "\$(cat "\$W/ssid2from")" ] && [ -f "\$W/ssid2" ] && s=\$(cat "\$W/ssid2")
  printf '<dictionary> {\n  InterfaceType : WiFi\n  LinkStatusActive : TRUE\n'
  [ "\$s" = NOLINE ] || printf '  BSSID : <redacted>\n  SSID : %s\n' "\$s"
  printf '}\n'
elif [ "\$1" = getoption ] && [ "\$2" = en1 ] && [ -n "$3" ]; then echo "$3"
elif [ "\$1" = getoption ] && [ "\$2" = en0 ]; then echo 192.168.1.1; fi
IPC
  # Stand-in arp. arp-macs: line N is the answer to the Nth call ("none" = incomplete);
  # arp-flip "N VALUE": the Nth call first selects VALUE in the stand-in tailscale.
  cat > "$WORK/bin/arp" <<'ARP'
#!/bin/bash
W="$(dirname "$0")/.."
echo "$*" >> "$W/arpargs"
n=$(( $(cat "$W/arpcount" 2>/dev/null || echo 0) + 1 )); echo $n > "$W/arpcount"
mac=aa:bb:cc:00:00:01
if [ -f "$W/arp-macs" ]; then m=$(sed -n "${n}p" "$W/arp-macs"); [ -n "$m" ] && mac=$m; fi
if [ -f "$W/arp-flip" ]; then read -r fn fv < "$W/arp-flip"; [ "$fn" = "$n" ] && printf '%s' "$fv" > "$W/selected"; fi
[ "$mac" = none ] && mac="(incomplete)"
echo "? (${@: -1}) at $mac on en1 ifscope [ethernet]"
ARP
  chmod +x "$WORK/bin/networksetup" "$WORK/bin/ifconfig" "$WORK/bin/ipconfig" "$WORK/bin/arp"
  PATH="$WORK/bin:$PATH" NET_GUARD_TAILSCALE="$WORK/bin/tailscale" NET_GUARD_DIR="$WORK/conf" \
    NET_GUARD_LOG="$WORK/log" NET_GUARD_SETTLE=0 bash "$SCRIPT" > "$WORK/out" 2>&1
  rc=$?
  rm -f "$WORK/bin/networksetup" "$WORK/bin/ifconfig" "$WORK/bin/ipconfig" "$WORK/bin/arp"
}
reset; printf 'Home Wi-Fi : guest\n' >> "$WORK/conf/trusted.txt"; select_node "$HOME_IP"
real_run active "Home Wi-Fi : guest" 10.0.0.1
check "reads the Wi-Fi port, name containing ' : ' kept whole" "$(calls)" "set --exit-node=;"
reset; real_run active "Home Wi-Fi : guest" 10.0.0.1
check "...so it does not match the shorter trusted name" "$(sel)" "$HOME_IP"
reset; real_run active NOLINE ""
check "connected Wi-Fi with no name and no router counts as untrusted" "$(sel)" "$HOME_IP"
reset; real_run active "<redacted>" 10.0.0.1
check "macOS hiding the name counts as untrusted" "$(sel)" "$HOME_IP"
reset; real_run inactive "Airport Free WiFi" 10.0.0.1
check "Wi-Fi not connected (Ethernet up with a router): nothing changed" "$rc|$(calls)" "0|"
reset; real_run none "Airport Free WiFi" 10.0.0.1
check "no Wi-Fi hardware: nothing changed" "$rc|$(calls)" "0|"
reset; real_run active "Airport Free WiFi" 10.0.0.1
check "router hardware address asked on the Wi-Fi port" "$(head -1 "$WORK/arpargs")|$(sed -n 4p "$WORK/conf/last-wifi")" "-n -i en1 10.0.0.1|aa:bb:cc:00:00:01"
reset; select_node "$HOME_IP"; real_run active "Home Wi-Fi" 10.0.0.1 "Airport Free WiFi"
check "trusted Wi-Fi, Mac joins untrusted Wi-Fi while it decides: not turned off" "$(calls)|$(sel)|$rc|$(count "Wi-Fi changed while deciding" "$WORK/log")" "|$HOME_IP|0|1"
reset; real_run active "Airport Free WiFi" 10.0.0.1 "Home Wi-Fi"
check "untrusted Wi-Fi, Mac joins trusted Wi-Fi while it decides: not turned on" "$(calls)|$(sel)|$rc" "||0"
reset; real_run active "Airport Free WiFi" 10.0.0.1 "Airport Free WiFi"
check "Wi-Fi the same on the second read: change goes ahead" "$(sel)" "$HOME_IP"
reset; echo "2 $OTHER_IP" > "$WORK/arp-flip"; real_run active "Airport Free WiFi" 10.0.0.1
check "you pick another node while the Wi-Fi is read again: not overridden" "$(calls)|$(sel)|$rc" "|$OTHER_IP|0"
reset; select_node "$HOME_IP"; echo "2 $OTHER_IP" > "$WORK/arp-flip"; real_run active "Home Wi-Fi" 10.0.0.1
check "trusted Wi-Fi, you switch nodes while the Wi-Fi is read again: not turned off" "$(calls)|$(sel)|$rc" "|$OTHER_IP|0"
reset; printf 'none\naa:bb:cc:00:00:01\n' > "$WORK/arp-macs"; real_run active "Airport Free WiFi" 10.0.0.1
check "router hardware unreadable first, readable on the second read: change goes ahead" "$(sel)" "$HOME_IP"
reset; printf 'aa:bb:cc:00:00:01\naa:bb:cc:00:00:02\n' > "$WORK/arp-macs"; real_run active "Airport Free WiFi" 10.0.0.1
check "router hardware different on the second read: changing nothing this time" "$(calls)|$(count "Wi-Fi changed while deciding" "$WORK/log")" "|1"

# The Wi-Fi is read a third time, after Tailscale: joining other Wi-Fi while Tailscale answers is seen.
reset; select_node "$HOME_IP"; SSID2_FROM=3 real_run active "Home Wi-Fi" 10.0.0.1 "Airport Free WiFi"
check "trusted Wi-Fi, Mac joins untrusted Wi-Fi during the last Tailscale read: not turned off" \
  "$(calls)|$(sel)|$rc|$(count "Wi-Fi changed while deciding" "$WORK/log")|$(cat "$WORK/reads")" "|$HOME_IP|0|1|3"
reset; SSID2_FROM=3 real_run active "Airport Free WiFi" 10.0.0.1 "Home Wi-Fi"
check "untrusted Wi-Fi, Mac joins trusted Wi-Fi during the last Tailscale read: not turned on" "$(calls)|$(sel)|$rc" "||0"

# --- after a plain refusal, a hand change is still a hand change ---
# Only a change cut off by the timeout can land late; a refused one can't, so a hand change after
# a refusal is left alone.
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-fails"
run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-fails"; select_node ""; peers "$(home)" "$(other)"
run "Airport Free WiFi" 10.0.0.1
check "refused off, you turn it off by hand, node back: left off" \
  "$(sel)|$(sed -n 2p "$WORK/conf/last-wifi")|$(count "changed by hand" "$WORK/log")" "|manual|1"
reset; touch "$WORK/set-fails"; run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-fails"
select_node "$HOME_IP"; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "refused on, you pick the node by hand, it goes offline: left alone" \
  "$(sel)|$(grep -c . "$WORK/calls")|$(sed -n 2p "$WORK/conf/last-wifi")" "$HOME_IP|1|manual"
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
check "set cut off by the timeout: the cut-off change is remembered" "$(sed -n 6p "$WORK/conf/last-wifi")" "$HOME_IP"
reset; touch "$WORK/set-fails"; run "Airport Free WiFi" 10.0.0.1
check "set refused: nothing remembered as pending" "$(sed -n 2p "$WORK/conf/last-wifi")|$(sed -n 6p "$WORK/conf/last-wifi")" "failed|"

# --- round 7: read-backs after a timeout, a refusal after a timeout, a timeout then other Wi-Fi ---
# Tailscale unreadable for the first read-back only: the second shows the change, so it is recorded
# as landed in the same run, and a hand undo before the next run is a hand change.
reset; touch "$WORK/set-applies-hangs"; echo 3 > "$WORK/status-fail-at"; TO=1 run "Airport Free WiFi" 10.0.0.1
rc1=$rc; st="$(sed -n 2p "$WORK/conf/last-wifi")|$(sed -n 3p "$WORK/conf/last-wifi")|$(sed -n 6p "$WORK/conf/last-wifi")"
rm "$WORK/set-applies-hangs"; select_node ""; run "Airport Free WiFi" 10.0.0.1
check "set lands, first read-back unreadable, second shows it: done, then your undo is left alone" \
  "$rc1|$st|$(sel)|$(sed -n 2p "$WORK/conf/last-wifi")|$(grep -c . "$WORK/calls")" "0|done|$HOME_IP|||manual|1"
# The same for turning it off: an off that lands while read-backs 1 and 2 can't be read.
# (TO=3 here and below, not 1: under heavy load one status read can take over a second.)
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-applies-hangs"
echo "5 6" > "$WORK/status-fail-at"; TO=3 run "Airport Free WiFi" 10.0.0.1; rc1=$rc
rm "$WORK/set-applies-hangs"; select_node "$HOME_IP"; run "Airport Free WiFi" 10.0.0.1
check "off lands, two read-backs unreadable, third shows it: then your hand pick is left alone" \
  "$rc1|$(sel)|$(sed -n 2p "$WORK/conf/last-wifi")|$(count "changed by hand" "$WORK/log")" "0|$HOME_IP|manual|1"
# A set that hangs and only lands at the 3rd read-back (status call 5): picked up in the same run.
reset; touch "$WORK/set-hangs"; echo "5 $HOME_IP" > "$WORK/set-lands-at"; TO=1 run "Airport Free WiFi" 10.0.0.1
check "set cut off, lands by the 3rd read-back: recorded as on, nothing pending" \
  "$rc|$(sel)|$(sed -n 2p "$WORK/conf/last-wifi")|$(sed -n 6p "$WORK/conf/last-wifi")" "0|$HOME_IP|done|"
# A set that hangs and never shows: 4 read-backs (status calls 3 to 6), then remembered as pending.
reset; touch "$WORK/set-hangs"; TO=3 run "Airport Free WiFi" 10.0.0.1
check "set cut off, never shows: 4 read-backs, then remembered" \
  "$rc|$(cat "$WORK/status-count")|$(sed -n 6p "$WORK/conf/last-wifi")" "1|6|$HOME_IP"
# A refusal does not read back more than once.
reset; touch "$WORK/set-fails"; run "Airport Free WiFi" 10.0.0.1
check "set refused: one read-back only" "$rc|$(cat "$WORK/status-count")" "1|3"
# A cut-off set, then the retry is refused, then the first set lands late: still net-guard's own
# change, so when the node dies it is turned off (Opus round 6, NEW 1).
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
touch "$WORK/set-fails"; run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-fails"; p6=$(sed -n 6p "$WORK/conf/last-wifi")
select_node "$HOME_IP"; run "Airport Free WiFi" 10.0.0.1; m=$(sed -n 2p "$WORK/conf/last-wifi")
peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "set cut off, retry refused, first set lands late: not a hand change, dead node turned off" \
  "$p6|$m|$(sel)|$(count "changed by hand" "$WORK/log")" "$HOME_IP|done||0"
# The same for turning it off: a cut-off off, the retry refused, the off lands late, node back on.
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"; touch "$WORK/set-fails"; run "Airport Free WiFi" 10.0.0.1
rm "$WORK/set-fails"; p6=$(sed -n 6p "$WORK/conf/last-wifi"); select_node ""; peers "$(home)" "$(other)"
run "Airport Free WiFi" 10.0.0.1
check "off cut off, retry refused, off lands late, node back: switched back on, not a hand change" \
  "$p6|$(sel)|$(count "changed by hand" "$WORK/log")" "none|$HOME_IP|0"
# A refusal on other Wi-Fi does not carry the first Wi-Fi's pending change.
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
touch "$WORK/set-fails"; run "Hotel Lobby" 10.0.1.1
check "set cut off on one Wi-Fi, refused on another: nothing pending there" "$(sed -n 6p "$WORK/conf/last-wifi")" ""
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"; p6=$(sed -n 6p "$WORK/conf/last-wifi")
touch "$WORK/set-fails"; run "Hotel Lobby" 10.0.1.1
check "off cut off on one Wi-Fi, refused on another: nothing pending there" "$p6|$(sed -n 6p "$WORK/conf/last-wifi")" "none|"
# A change cut off on one Wi-Fi that shows up on another is not taken as that change landing late
# (Opus round 6, NEW 3).
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
select_node "$HOME_IP"; run "Hotel Lobby" 10.0.1.1
check "change cut off on one Wi-Fi, same node selected on another: not taken as landing late" \
  "$(count "went through" "$WORK/log")|$(sed -n 2p "$WORK/conf/last-wifi")|$(sel)" "0|done|$HOME_IP"

# --- round 8 ---
st() { sed -n "$1p" "$WORK/conf/last-wifi"; }
# Sol round 7, BLOCKER 1: every change lands but times out unconfirmed, and you undo it before each
# check. It is made again once; when that second try is not confirmed either, it stops on this Wi-Fi.
reset; touch "$WORK/set-applies-hangs"; echo "3 4 5 6 9 10 11 12" > "$WORK/status-fail-at"
TO=1 run "Airport Free WiFi" 10.0.0.1; select_node ""; TO=1 run "Airport Free WiFi" 10.0.0.1; rc2=$rc; select_node ""
TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1
check "on, unconfirmed twice, you undo it each time: made again once, then left off and told" \
  "$(grep -c . "$WORK/calls")|$rc2|$(sel)|$(st 2)|$(count "Not trying again" "$WORK/notify")" "2|1||unsure|1"
reset; select_node "$HOME_IP"; touch "$WORK/set-applies-hangs"; echo "3 4 5 6 9 10 11 12" > "$WORK/status-fail-at"
TO=1 run "Home Wi-Fi" 192.168.1.1; select_node "$HOME_IP"; TO=1 run "Home Wi-Fi" 192.168.1.1; select_node "$HOME_IP"
TO=1 run "Home Wi-Fi" 192.168.1.1; TO=1 run "Home Wi-Fi" 192.168.1.1
check "off, unconfirmed twice, you undo it each time: made again once, then left on and told" \
  "$(grep -c . "$WORK/calls")|$(sel)|$(st 2)|$(count "Not trying again" "$WORK/notify")" "2|$HOME_IP|unsure|1"
# The same on untrusted Wi-Fi with the node offline (turning it off): stops after two as well.
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1
check "dead node, off cut off twice: no third try" "$(grep -cx "set --exit-node=" "$WORK/calls")|$(st 2)" "2|unsure"
# A refusal between the two cut-off tries does not reset the count.
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
touch "$WORK/set-fails"; run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-fails"; touch "$WORK/set-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1
check "cut off, refused, cut off: stops, no fourth try" "$(grep -c . "$WORK/calls")|$(st 2)" "3|unsure"
# After it stops, the change still showing up late is taken as its own.
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1
rm "$WORK/set-hangs"; select_node "$HOME_IP"; run "Airport Free WiFi" 10.0.0.1
check "stopped after two, then the change shows up: taken as its own" \
  "$(st 2)|$(st 3)|$(count "went through" "$WORK/log")|$(count "changed by hand" "$WORK/log")" "done|$HOME_IP|1|0"
# One cut-off try on a different Wi-Fi does not count toward this one.
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Hotel Lobby" 10.0.1.1
check "cut off on one Wi-Fi, then on another: not stopped there" "$(st 2)" "failed"

# Sol round 7, BLOCKER 2 and Opus round 7, NEW 1: a cut-off set, then the node goes offline (wait),
# then the set lands: still net-guard's own, so the dead node is turned off, not left selected.
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1; w="$(st 2)|$(st 6)"
select_node "$HOME_IP"; run "Airport Free WiFi" 10.0.0.1
check "set cut off, node offline (waiting), set lands: dead node turned off, not a hand change" \
  "$w|$(sel)|$(count "changed by hand" "$WORK/log")|$(st 2)" "offline|$HOME_IP||0|offline"
# The inverse (Opus round 7, NEW 2): a cut-off off of a dead node, the node comes back (kept on),
# then the off lands: still net-guard's own, so it is switched back on.
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"; peers "$(home)" "$(other)"
run "Airport Free WiFi" 10.0.0.1; k="$(st 2)|$(st 6)"; select_node ""; run "Airport Free WiFi" 10.0.0.1
check "off cut off, node back (kept), off lands: switched back on, not a hand change" \
  "$k|$(sel)|$(count "changed by hand" "$WORK/log")" "done|none|$HOME_IP|0"
# The carried change is watched for PENDING_MAX (10 minutes) only: after that your hand change is
# yours (Opus round 7, NEW 2: a carried change must not sit there for good).
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"; peers "$(home)" "$(other)"
run "Airport Free WiFi" 10.0.0.1; sed -i '' "7s/.*/$(ago 601)/" "$WORK/conf/last-wifi"
select_node ""; run "Airport Free WiFi" 10.0.0.1; run "Airport Free WiFi" 10.0.0.1
check "kept change older than 10 minutes, you turn it off: left off, you're told" \
  "$(sel)|$(st 2)|$(count "NOT protected. Leaving it off" "$WORK/notify")" "|manual|1"
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
sed -i '' "7s/.*/$(ago 601)/" "$WORK/conf/last-wifi"; select_node "$HOME_IP"; run "Airport Free WiFi" 10.0.0.1
check "waited change older than 10 minutes shows up: a hand change, left on, warned it's offline" \
  "$(sel)|$(st 2)|$(count "selected but offline" "$WORK/notify")" "$HOME_IP|manual|1"
# A change that never ran is not carried: plain waiting and keeping remember nothing.
reset; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "waiting with nothing cut off: nothing remembered" "$(st 6)|$(st 7)" "|0"
# A change cut off on one Wi-Fi is not carried into waiting on another.
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
peers "$(home offline)" "$(other)"; run "Hotel Lobby" 10.0.1.1
check "set cut off on one Wi-Fi, waiting on another: nothing carried" "$(st 2)|$(st 6)" "offline|"
# A node you pick by hand while it's offline: left on, warned once.
reset; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1; select_node "$HOME_IP"
run "Airport Free WiFi" 10.0.0.1; run "Airport Free WiFi" 10.0.0.1
check "you pick your offline node by hand: left on, warned once" "$(sel)|$(count "selected but offline" "$WORK/notify")" "$HOME_IP|1"

# Sol round 7, BLOCKER 3: your settings edited while it decides (during the last Tailscale read):
# no change now; the next run uses the new settings.
reset; echo "2 config exit_node=other-box" > "$WORK/conf-edit-at"; run "Airport Free WiFi" 10.0.0.1; r1="$(calls)|$rc"
run "Airport Free WiFi" 10.0.0.1
check "exit_node edited while deciding: old node not turned on, new one next run" \
  "$r1|$(count "settings changed while deciding" "$WORK/log")|$(calls)|$(sel)" "|0|1|set --exit-node=$OTHER_IP;|$OTHER_IP"
reset; printf '2 trusted.txt Home Wi-Fi\nAirport Free WiFi' > "$WORK/conf-edit-at"; run "Airport Free WiFi" 10.0.0.1
check "Wi-Fi added to trusted while deciding: not turned on" "$(calls)|$(sel)|$(count "changing nothing this time" "$WORK/log")" "||1"
reset; select_node "$HOME_IP"; echo "2 config exit_node=other-box" > "$WORK/conf-edit-at"; run "Home Wi-Fi" 192.168.1.1
check "exit_node edited while deciding to turn yours off: not turned off now" "$(calls)|$(sel)" "|$HOME_IP"

# Sol round 7, FIX: all read-backs after one change share one budget (NET_GUARD_READBACK), so a slow
# Tailscale can't hold the run open for minutes. Status hangs from the first read-back on.
reset; touch "$WORK/set-hangs"; echo 3 > "$WORK/status-hangs-from"; SECONDS=0; TO=3 GAP=1 RB=3 run "Airport Free WiFi" 10.0.0.1; t=$SECONDS
check "read-backs stop at their shared budget" "$rc|$([ "$t" -lt 12 ] && echo bounded)|$([ "$(cat "$WORK/status-count")" -lt 6 ] && echo fewer)" "1|bounded|fewer"
# The budget also bounds each Tailscale call inside a read-back (a refused change reads back once).
# Timing bars in these budget tests are set well apart: a correct run stops at the budget (about 1 to
# 4 seconds even on a busy Mac), a broken one waits out a Tailscale hang (20 seconds) or the timeout.
reset; touch "$WORK/set-fails"; echo 3 > "$WORK/status-hangs-from"; SECONDS=0; TO=10 RB=1 run "Airport Free WiFi" 10.0.0.1; t=$SECONDS
check "a read-back's Tailscale call stops at the budget, not the timeout" "$rc|$([ "$t" -lt 6 ] && echo bounded)" "1|bounded"
# Opus round 7, NOTE 3: the gap between read-backs is really waited. The same run with no gap and
# with a 3-second gap (3 gaps, 9 seconds) must differ by at least 4 seconds. Comparing two runs,
# rather than checking one run's total, keeps the timeout and the read-backs' own time out of the
# measure. (A 2-second gap once fell short with two suites running at once: the bars are kept apart.)
reset; touch "$WORK/set-hangs"; SECONDS=0; TO=1 GAP=0 run "Airport Free WiFi" 10.0.0.1; t0=$SECONDS
reset; touch "$WORK/set-hangs"; SECONDS=0; TO=1 GAP=3 run "Airport Free WiFi" 10.0.0.1; t=$SECONDS
check "read-backs are RETRY_GAP apart" "$rc|$(cat "$WORK/status-count")|$([ $(( t - t0 )) -ge 4 ] && echo waited)" "1|6|waited"

# --- round 9 ---
# All three seats, round 8: an edit after your settings were read but before the old checksum (the
# settle wait and the Wi-Fi read) was taken as the settings the run used. Now the checksum is of the
# very bytes the run decided on, so the edit changes nothing now and the next run uses it.
reset; echo "1 config exit_node=other-box" > "$WORK/read-edit"; real_run active "Airport Free WiFi" 10.0.0.1
r1="$(calls)|$(sel)|$(count "settings changed while deciding" "$WORK/log")"; rm "$WORK/read-edit"
real_run active "Airport Free WiFi" 10.0.0.1
check "exit_node edited during the Wi-Fi read: old node not turned on, new one next run" \
  "$r1|$(calls)|$(sel)" "||1|set --exit-node=$OTHER_IP;|$OTHER_IP"
reset; select_node "$HOME_IP"; echo "1 config exit_node=other-box" > "$WORK/read-edit"
real_run active "Home Wi-Fi" 10.0.0.1
check "exit_node edited during the Wi-Fi read on trusted Wi-Fi: not turned off now" "$(calls)|$(sel)" "|$HOME_IP"
# The fingerprint saved is of the bytes the run decided on, not a later read: your Wi-Fi taken off
# the trusted list during the Wi-Fi read changes nothing now, and the next run sees a new
# fingerprint and turns the exit node on.
reset; echo "1 trusted.txt x" > "$WORK/read-edit"; real_run active "Home Wi-Fi" 10.0.0.1
r1="$(calls)|$(sel)"; rm "$WORK/read-edit"; real_run active "Home Wi-Fi" 10.0.0.1
check "Wi-Fi taken off trusted during the Wi-Fi read: nothing now, turned on next run" \
  "$r1|$(calls)|$(sel)" "||set --exit-node=$HOME_IP;|$HOME_IP"

# All three seats, round 8: after it stops (unsure), the late landing is watched for 10 minutes
# only, like done and offline; after that your hand change is yours.
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
s7=$(st 7); u="$(st 2)|$([ "${s7%:*}" = "$BOOT" ] && [ $(( $(mono_now) - ${s7##*:} )) -lt 60 ] && echo stamped)"
peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
sed -i '' "7s/.*/$(ago 601)/" "$WORK/conf/last-wifi"; select_node ""; run "Airport Free WiFi" 10.0.0.1
check "stopped (unsure) over 10 minutes ago, you turn it off: left off, not turned back on" \
  "$u|$(grep -c . "$WORK/calls")|$(sel)|$(st 2)|$(count "went through" "$WORK/log")" "unsure|stamped|3||manual|0"

# Neon round 8, FIX 3: a cut-off change past its 10 minutes is forgotten, so a new cut-off change
# to the same target later is a first one (one retry left), not the second.
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
sed -i '' "7s/.*/$(ago 601)/" "$WORK/conf/last-wifi"; peers "$(home)" "$(other)"
touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1
check "an expired cut-off change doesn't count as the first try" \
  "$(st 2)|$(count "Not trying again" "$WORK/notify")" "failed|0"

# Sol round 8, FIX: your exit node picked by hand while offline is warned about even when you had
# already changed it by hand on this Wi-Fi, once each time it starts.
reset; run "Airport Free WiFi" 10.0.0.1; select_node ""; run "Airport Free WiFi" 10.0.0.1
peers "$(home offline)" "$(other)"; select_node "$HOME_IP"; run "Airport Free WiFi" 10.0.0.1; run "Airport Free WiFi" 10.0.0.1
w1="$(count "selected but offline" "$WORK/notify")"
peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "already changed by hand, then you pick your offline node: left on, warned once each time" \
  "$w1|$(count "selected but offline" "$WORK/notify")|$(grep -c . "$WORK/calls")|$(sel)" "1|2|1|$HOME_IP"
# After it gives up turning a dead node off, the offline warning isn't sent on top of the stop notice.
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"; run "Airport Free WiFi" 10.0.0.1
check "stopped turning a dead node off: told once, not twice" \
  "$(count "Not trying again" "$WORK/notify")|$(count "selected but offline" "$WORK/notify")" "1|0"

# Sol round 8, FIX: the read-back budget is on the monotonic clock, so setting the Mac's clock back
# mid-run can't stretch it. Here every new process sees the wall clock 1000 seconds further back
# (`date` and Python's time.time() both); monotonic time is untouched.
reset; mkdir -p "$WORK/clockback"
cat > "$WORK/clockback/sitecustomize.py" <<'PYC'
import os, time
_f = os.path.join(os.path.dirname(os.path.abspath(__file__)), "n")
try: _n = int(open(_f).read())
except Exception: _n = 0
open(_f, "w").write(str(_n + 1))
_real = time.time
time.time = lambda: _real() - 1000 * _n
PYC
printf '#!/bin/bash\nW="$(dirname "$0")/../clockback"; n=$(cat "$W/n" 2>/dev/null || echo 0); echo $((n + 1)) > "$W/n"\nif [ "$1" = +%%s ]; then echo $(( $(/bin/date +%%s) - 1000 * n )); else exec /bin/date "$@"; fi\n' > "$WORK/bin/date"
chmod +x "$WORK/bin/date"; touch "$WORK/set-fails"; echo 3 > "$WORK/status-hangs-from"
SECONDS=0; PYTHONPATH="$WORK/clockback" TO=10 RB=1 run "Airport Free WiFi" 10.0.0.1; t=$SECONDS
c=$(cat "$WORK/clockback/n" 2>/dev/null); rm -rf "$WORK/bin/date" "$WORK/clockback"
check "read-back budget holds when the clock is set back mid-run" "$rc|$([ "$t" -lt 6 ] && echo bounded)|$([ "${c:-0}" -gt 3 ] && echo clock-moved)" "1|bounded|clock-moved"
# After it gives up turning your node off on trusted Wi-Fi (it was online), the node then goes
# offline while still selected: warned, since net-guard won't change it on this Wi-Fi.
reset; select_node "$HOME_IP"; touch "$WORK/set-hangs"; TO=1 run "Home Wi-Fi" 192.168.1.1; TO=1 run "Home Wi-Fi" 192.168.1.1
rm "$WORK/set-hangs"; u="$(st 2)"; peers "$(home offline)" "$(other)"; run "Home Wi-Fi" 192.168.1.1
check "stopped on trusted Wi-Fi, your node then goes offline while selected: warned" \
  "$u|$(sel)|$(count "selected but offline" "$WORK/notify")" "unsure|$HOME_IP|1"

# --- round 10 ---
# Neon round 9, BLOCKER: Apple's /usr/bin/python3 (3.9) starts time.monotonic() near 0 in every
# process, so a deadline from one process meant nothing in the next. Here every new Python process
# gets a time.monotonic() that starts at 0 (CLOCK_MONOTONIC is untouched); the shared read-back budget
# must still hold. (Run the whole suite with NET_GUARD_TEST_PYTHON=/usr/bin/python3 for the real thing.)
restartmono() {  # every new Python process gets a time.monotonic() that starts at 0
  mkdir -p "$WORK/shift"
  printf 'import time\n_r = time.monotonic; _s = _r()\ntime.monotonic = lambda: _r() - _s\n' > "$WORK/shift/sitecustomize.py"
}
reset; restartmono
touch "$WORK/set-hangs"; echo 3 > "$WORK/status-hangs-from"
SECONDS=0; PYTHONPATH="$WORK/shift" TO=3 GAP=1 RB=3 run "Airport Free WiFi" 10.0.0.1; t=$SECONDS
check "read-back budget holds when Python's monotonic clock restarts in every process" \
  "$rc|$([ "$t" -lt 12 ] && echo bounded)|$([ "$(cat "$WORK/status-count")" -lt 6 ] && echo fewer)" "1|bounded|fewer"
# The same clock, each part on its own. A refused change reads back once: that Tailscale call gets
# what is left of the 1-second budget, not the 15-second timeout (status hangs 20 seconds).
reset; restartmono; touch "$WORK/set-fails"; echo 3 > "$WORK/status-hangs-from"
SECONDS=0; PYTHONPATH="$WORK/shift" TO=15 RB=1 run "Airport Free WiFi" 10.0.0.1; t=$SECONDS
check "monotonic clock restarting: a read-back's Tailscale call stops at the budget" "$rc|$([ "$t" -lt 8 ] && echo bounded)" "1|bounded"
# A change cut off by the timeout: no 4-second wait is started that would end past the 3-second budget.
reset; restartmono; touch "$WORK/set-hangs"
SECONDS=0; PYTHONPATH="$WORK/shift" TO=1 GAP=4 RB=3 run "Airport Free WiFi" 10.0.0.1; t=$SECONDS
check "monotonic clock restarting: no wait past the read-back budget" "$rc|$([ "$t" -lt 8 ] && echo bounded)" "1|bounded"

# Sol round 9, BLOCKER 1: one checksum of both files joined together can't see a line moved from the
# end of config to the start of trusted.txt. Each file now has its own fingerprint.
reset; printf 'exit_node=home-box\nAirport Free WiFi\n' > "$WORK/conf/config"; printf 'Home Wi-Fi\n' > "$WORK/conf/trusted.txt"
run "Airport Free WiFi" 10.0.0.1; s1=$(sel)
printf 'exit_node=home-box\n' > "$WORK/conf/config"; printf 'Airport Free WiFi\nHome Wi-Fi\n' > "$WORK/conf/trusted.txt"
run "Airport Free WiFi" 10.0.0.1
check "a line moved from the end of config to the start of trusted.txt: now trusted, turned off" \
  "$s1|$(sel)|$(calls)" "$HOME_IP||set --exit-node=$HOME_IP;set --exit-node=;"
# The same move made while it decides (during the last Tailscale read): no change now.
reset; printf 'exit_node=home-box\nAirport Free WiFi\n' > "$WORK/conf/config"; printf 'Home Wi-Fi\n' > "$WORK/conf/trusted.txt"
echo "2 config exit_node=home-box" > "$WORK/conf-edit-at"; printf '2 trusted.txt Airport Free WiFi\nHome Wi-Fi' > "$WORK/conf-edit2-at"
run "Airport Free WiFi" 10.0.0.1
check "a line moved between the two files while it decides: not turned on" \
  "$(calls)|$(sel)|$(count "settings changed while deciding" "$WORK/log")" "||1"

# Sol round 9, BLOCKER 2: the 10-minute and one-hour limits were timed on the date, so setting the
# Mac's clock back kept an old record alive. They are now timed on CLOCK_MONOTONIC with the startup's
# id. timeshift WALL MONO: every process of the next run sees the date moved WALL seconds and
# CLOCK_MONOTONIC moved MONO seconds (a stand-in `date`, and Python's time.time and clock_gettime).
timeshift() {
  mkdir -p "$WORK/shift"
  printf 'import time\n_t = time.time; _c = time.clock_gettime\ntime.time = lambda: _t() + (%s)\n' "$1" > "$WORK/shift/sitecustomize.py"
  printf 'time.clock_gettime = lambda c: _c(c) + ((%s) if c == time.CLOCK_MONOTONIC else 0)\n' "$2" >> "$WORK/shift/sitecustomize.py"
  printf '#!/bin/bash\nif [ "$1" = +%%s ]; then echo $(( $(/bin/date +%%s) + (%s) )); else exec /bin/date "$@"; fi\n' "$1" > "$WORK/bin/date"
  chmod +x "$WORK/bin/date"
}
fakeboot() { printf '#!/bin/bash\n[ "$*" = "-n kern.bootsessionuuid" ] && printf "%%s" "%s"\nexit 0\n' "$1" > "$WORK/bin/sysctl"; chmod +x "$WORK/bin/sysctl"; }
# stopped_off: node on, then offline, the off cut off twice (unsure, watching for the off), node back.
stopped_off() {
  reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"
  TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
  peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1; select_node ""
}
off_result() { echo "$(sel)|$(st 2)|$(count "went through" "$WORK/log")|$(grep -c . "$WORK/calls")"; }
stopped_off; timeshift -86400 601; PYTHONPATH="$WORK/shift" run "Airport Free WiFi" 10.0.0.1
check "clock set back a day, 11 minutes pass, you turn it off: left off" "$(off_result)" "|manual|0|3"
stopped_off; timeshift 0 -1000; PYTHONPATH="$WORK/shift" run "Airport Free WiFi" 10.0.0.1
check "a stopped change stamped later than now: forgotten" "$(off_result)" "|manual|0|3"
stopped_off; fakeboot "00000000-0000-0000-0000-000000000000"; run "Airport Free WiFi" 10.0.0.1
check "a stopped change from before a restart: forgotten" "$(off_result)" "|manual|0|3"
stopped_off; fakeboot ""; run "Airport Free WiFi" 10.0.0.1
check "startup id unreadable: a stopped change is forgotten" "$(off_result)" "|manual|0|3"
# Startup id unreadable the whole time: nothing can be timed, so the stopped change is forgotten at once.
reset; fakeboot ""; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"
TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1; rm "$WORK/set-hangs"
peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1; select_node ""; run "Airport Free WiFi" 10.0.0.1
check "startup id never readable: stopped change not stamped, forgotten" "$(st 7)|$(off_result)" "0||manual|0|3"
# Within its 10 minutes on the Mac's clock, a date moved forward a day doesn't end the watch.
reset; touch "$WORK/set-hangs"; TO=1 run "Airport Free WiFi" 10.0.0.1; TO=1 run "Airport Free WiFi" 10.0.0.1
rm "$WORK/set-hangs"; select_node "$HOME_IP"; timeshift 86400 0; PYTHONPATH="$WORK/shift" run "Airport Free WiFi" 10.0.0.1
check "date moved forward a day, change shows up within 10 minutes: taken as its own" \
  "$(st 2)|$(count "went through" "$WORK/log")|$(count "changed by hand" "$WORK/log")" "done|1|0"
# The one-hour limit on a hand change on hidden Wi-Fi, the same way.
hidden_off() { reset; run "<redacted>" 192.168.1.1; select_node ""; run "<redacted>" 192.168.1.1; run "<redacted>" 192.168.1.1; }
hidden_off; timeshift -86400 3601; PYTHONPATH="$WORK/shift" run "<redacted>" 192.168.1.1
check "hidden Wi-Fi, clock set back a day, an hour passes: decided fresh" "$(sel)|$(st 2)" "$HOME_IP|done"
hidden_off; timeshift 86400 0; PYTHONPATH="$WORK/shift" run "<redacted>" 192.168.1.1
check "hidden Wi-Fi, date moved forward a day, within the hour: hand change kept" "$(sel)|$(st 2)" "|manual"
hidden_off; fakeboot "00000000-0000-0000-0000-000000000000"; run "<redacted>" 192.168.1.1
check "hidden Wi-Fi, hand change from before a restart: decided fresh" "$(sel)|$(st 2)" "$HOME_IP|done"

# Sol round 9, FIX (= Opus NOTE 1): that the offline warning was given was read from the last log
# line, so a run that couldn't read Tailscale (and logged that) made it repeat. Now it is kept in the
# state file.
reset; peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1; select_node "$HOME_IP"
run "Airport Free WiFi" 10.0.0.1; echo garbage > "$WORK/backend"; run "Airport Free WiFi" 10.0.0.1
rm "$WORK/backend"; run "Airport Free WiFi" 10.0.0.1; echo fail > "$WORK/prefs"; run "Airport Free WiFi" 10.0.0.1
rm "$WORK/prefs"; run "Airport Free WiFi" 10.0.0.1; w1="$(count "selected but offline" "$WORK/notify")|$(st 8)"
peers "$(home)" "$(other)"; run "Airport Free WiFi" 10.0.0.1; w2="$(st 8)|$(count "no longer selected-and-offline" "$WORK/log")"
peers "$(home offline)" "$(other)"; run "Airport Free WiFi" 10.0.0.1
check "offline warning not repeated after runs that couldn't read Tailscale; given again once it ends and restarts" \
  "$w1|$w2|$(count "selected but offline" "$WORK/notify")|$(sel)" "1|yes||1|2|$HOME_IP"

# Opus round 10, NOTE 2: nothing pinned set_warned keeping lines 6 and 7. The warning ends (node back)
# while the off is still watched; the off then shows up within 10 minutes: taken as its own.
stopped_off; run "Airport Free WiFi" 10.0.0.1
check "warning ended while an off is watched, off shows up within 10 minutes: taken as its own" \
  "$(off_result)" "$HOME_IP|done|1|4"

# Sol round 10, BLOCKER 2: the stamp for the 10-minute watch was taken at the start of the run, before
# the change and its read-back (up to about 50 seconds), so the watch could end early. stepclock K E:
# CLOCK_MONOTONIC moves K seconds for every change tried so far (a line in $WORK/calls) plus E, so a
# run's own change moves its clock forward mid-run.
stepclock() {
  mkdir -p "$WORK/shift"
  printf 'import time\n_c = time.clock_gettime\ndef _n():\n    try:\n        return sum(1 for _ in open("%s"))\n    except OSError:\n        return 0\n' "$WORK/calls" > "$WORK/shift/sitecustomize.py"
  printf 'time.clock_gettime = lambda c: _c(c) + ((%s * _n() + %s) if c == time.CLOCK_MONOTONIC else 0)\n' "$1" "$2" >> "$WORK/shift/sitecustomize.py"
}
# Turning on: the second try is cut off and takes 100 s; the on lands late; 550 s after it stopped
# retrying (650 s after that run started) the node is seen selected and offline: net-guard's own
# change going through, so the offline node in use is turned off.
reset; touch "$WORK/set-hangs"; stepclock 100 0
PYTHONPATH="$WORK/shift" TO=1 run "Airport Free WiFi" 10.0.0.1; PYTHONPATH="$WORK/shift" TO=1 run "Airport Free WiFi" 10.0.0.1
rm "$WORK/set-hangs"; select_node "$HOME_IP"; peers "$(home offline)" "$(other)"; stepclock 100 550
PYTHONPATH="$WORK/shift" run "Airport Free WiFi" 10.0.0.1
check "on stopped after a slow try, lands late, node offline within 10 minutes of the stop: turned off" \
  "$(sel)|$(st 2)|$(count "went through" "$WORK/log")|$(count "changed by hand" "$WORK/log")" "|offline|1|0"
# Turning off: the same in the other direction.
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"; stepclock 100 0
PYTHONPATH="$WORK/shift" TO=1 run "Airport Free WiFi" 10.0.0.1; PYTHONPATH="$WORK/shift" TO=1 run "Airport Free WiFi" 10.0.0.1
rm "$WORK/set-hangs"; select_node ""; stepclock 100 550; PYTHONPATH="$WORK/shift" run "Airport Free WiFi" 10.0.0.1
check "off stopped after a slow try, lands late within 10 minutes of the stop: taken as its own" \
  "$(sel)|$(st 2)|$(count "went through" "$WORK/log")|$(count "NOT protected. Leaving" "$WORK/notify")" "|offline|1|0"
# Control: 10 minutes after the stop have passed: forgotten, a hand change.
reset; run "Airport Free WiFi" 10.0.0.1; peers "$(home offline)" "$(other)"; touch "$WORK/set-hangs"; stepclock 100 0
PYTHONPATH="$WORK/shift" TO=1 run "Airport Free WiFi" 10.0.0.1; PYTHONPATH="$WORK/shift" TO=1 run "Airport Free WiFi" 10.0.0.1
rm "$WORK/set-hangs"; select_node ""; stepclock 100 610; PYTHONPATH="$WORK/shift" run "Airport Free WiFi" 10.0.0.1
check "off stopped after a slow try, lands after 10 minutes from the stop: a hand change" \
  "$(st 2)|$(count "went through" "$WORK/log")" "manual|0"

# Sol round 10, BLOCKER 1: a record from the version before (one checksum of both files joined) didn't
# match the new key, so installing this version undid a hand pick. legacy_key: that form for this run.
legacy_key() { printf '%s|%s|%s' "$1" "$2" "$( { cat "$WORK/conf/config"; cat "$WORK/conf/trusted.txt"; } | cksum | tr -d ' \t')"; }
# Trusted Wi-Fi, exit node picked by hand: left alone, and the record is rewritten in the current form.
reset; select_node "$HOME_IP"
printf '%s\nmanual\n%s\n\n%s\n\n0\n' "$(legacy_key "Home Wi-Fi" 192.168.1.1)" "$HOME_IP" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Home Wi-Fi" 192.168.1.1
check "record from the version before, trusted Wi-Fi, picked by hand: left alone, key rewritten" \
  "$(calls)|$(sel)|$(st 2)|$(st 1 | grep -c '|config:.*;trusted:')|$(sed -n '$=' "$WORK/conf/last-wifi")" "|$HOME_IP|manual|1|8"
# Control: the same record, but the trusted list was edited since it was written: decided fresh.
reset; select_node "$HOME_IP"
printf '%s\nmanual\n%s\n\n%s\n\n0\n' "$(legacy_key "Home Wi-Fi" 192.168.1.1)" "$HOME_IP" "$(date +%s)" > "$WORK/conf/last-wifi"
echo "Old Cafe" >> "$WORK/conf/trusted.txt"; run "Home Wi-Fi" 192.168.1.1
check "record from the version before, settings edited since: decided fresh" "$(sel)|$(st 2)" "|done"
# Sol round 13, BLOCKER: a kept hand change on hidden Wi-Fi from the version before was timed on the
# date, which can't be verified; ended at once, an explicit k at the installer was undone on the first
# check. It is timed from that check: kept for MANUAL_MAX, then decided fresh.
reset; printf '%s\nmanual\nnone\n\n%s\n\n0\n' "$(legacy_key "<redacted>" 192.168.1.1)" "$(date +%s)" > "$WORK/conf/last-wifi"
run "<redacted>" 192.168.1.1; c1="$(calls)|$(sel)|$(st 2)|$(st 5 | grep -c "^$BOOT:")"
age_manual; run "<redacted>" 192.168.1.1
check "record from the version before, hidden Wi-Fi hand change (off): kept from the first check, fresh after MANUAL_MAX" \
  "$c1|$(sel)|$(st 2)" "||manual|1|$HOME_IP|done"
# The same on named untrusted Wi-Fi whose router hardware can't be read.
reset; printf '%s\nmanual\nnone\n\n%s\n\n0\n' "$(legacy_key "Airport Free WiFi" 10.0.0.1)" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Airport Free WiFi" 10.0.0.1; c1="$(calls)|$(sel)|$(st 2)"
run "Airport Free WiFi" 10.0.0.1; c2="$(calls)|$(st 2)"
age_manual; run "Airport Free WiFi" 10.0.0.1
check "record from the version before, untrusted Wi-Fi, router hardware unreadable, hand change (off): kept, fresh after MANUAL_MAX" \
  "$c1|$c2|$(sel)|$(st 2)" "||manual||manual|$HOME_IP|done"
# The rewritten record carries the time of that first check; later checks leave it (they don't save), so
# the hour doesn't restart at each one: line 5 is the same after the second check, fresh after MANUAL_MAX.
reset; printf '%s\nmanual\nnone\n\n%s\n\n0\n' "$(legacy_key "<redacted>" 192.168.1.1)" "$(date +%s)" > "$WORK/conf/last-wifi"
run "<redacted>" 192.168.1.1; c1="$(calls)|$(st 2)"; s1=$(st 5)
run "<redacted>" 192.168.1.1; c2="$(calls)|$(sel)|$(st 2)|$([ "$(st 5)" = "$s1" ] && echo same5)"
age_manual; run "<redacted>" 192.168.1.1
check "record from the version before, hidden Wi-Fi hand change: the second check doesn't restart its hour, fresh after MANUAL_MAX" \
  "$c1|$c2|$(sel)|$(st 2)" "|manual|||manual|same5|$HOME_IP|done"
# If the Mac's clock can't be read at that first check (here: no startup id), the kept hand change ends
# there, as install.sh says: decided at the first check.
reset; fakeboot ""; printf '%s\nmanual\nnone\n\n%s\n\n0\n' "$(legacy_key "<redacted>" 192.168.1.1)" "$(date +%s)" > "$WORK/conf/last-wifi"
run "<redacted>" 192.168.1.1
check "record from the version before, hidden Wi-Fi hand change, clock unreadable: decided at the first check" \
  "$(calls)|$(sel)|$(st 2)" "set --exit-node=$HOME_IP;|$HOME_IP|done"
# Sol round 14, BLOCKER 2: the same name and router address, but other router hardware: another Wi-Fi.
# The first check there stops before saving (Tailscale can't be read at its last look); the next can't
# read the router hardware. The record must not come back as a freshly timed hand pick: turned on.
reset; printf '%s\nmanual\nnone\naa:bb:cc:00:00:01\n%s\n\n0\n' "$(legacy_key "Airport Free WiFi" 10.0.0.1)" "$(date +%s)" > "$WORK/conf/last-wifi"
echo 2 > "$WORK/status-fail-at"; run "Airport Free WiFi" 10.0.0.1 aa:bb:cc:00:00:02; c1="$(calls)|$(sel)|$(count 'Tailscale changed while deciding' "$WORK/log")"
rm "$WORK/status-fail-at"; run "Airport Free WiFi" 10.0.0.1
check "record from the version before, other router hardware, first check stops before saving, next can't read it: turned on" \
  "$c1|$(calls)|$(sel)|$(st 2)" "||1|set --exit-node=$HOME_IP;|$HOME_IP|done"
# Control: the same record on the router hardware it was written on: kept (a hand pick, left off).
reset; printf '%s\nmanual\nnone\naa:bb:cc:00:00:01\n%s\n\n0\n' "$(legacy_key "Airport Free WiFi" 10.0.0.1)" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Airport Free WiFi" 10.0.0.1 aa:bb:cc:00:00:01; run "Airport Free WiFi" 10.0.0.1
check "record from the version before, same router hardware: kept, then kept with the hardware unreadable" \
  "$(calls)|$(sel)|$(st 2)|$(st 4)" "||manual|aa:bb:cc:00:00:01"
# Sol round 11, BLOCKER: that checksum can't see a line moved between the two files, so only a hand
# change in the older form is kept; any other record in it is decided fresh. A watched change (unsure,
# with a cut-off change pending) is decided fresh: turned on, nothing pending carried over.
reset; printf '%s\nunsure\nnone\n\n0\n%s\n%s\n' "$(legacy_key "Airport Free WiFi" 10.0.0.1)" "$HOME_IP" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Airport Free WiFi" 10.0.0.1
check "record from the version before, watched change (not a hand change): decided fresh" \
  "$(calls)|$(sel)|$(st 2)|$(st 6)|$(count "went through" "$WORK/log")" "set --exit-node=$HOME_IP;|$HOME_IP|done||0"
# The first trusted-list line moved to the end of config: same joined checksum, but that Wi-Fi is no
# longer trusted. A done record from when it was trusted (left off) is decided fresh: turned on.
reset; printf 'exit_node=home-box\nAirport Free WiFi\n' > "$WORK/conf/config"; printf 'Home Wi-Fi\n' > "$WORK/conf/trusted.txt"
printf '%s\ndone\nnone\n\n0\n\n0\n' "$(legacy_key "Airport Free WiFi" 10.0.0.1)" > "$WORK/conf/last-wifi"
run "Airport Free WiFi" 10.0.0.1
check "record from the version before, done, trusted line moved to the end of config: turned on" \
  "$(calls)|$(sel)|$(st 2)" "set --exit-node=$HOME_IP;|$HOME_IP|done"
# The reverse move: the last config line moved to the start of trusted.txt, so that Wi-Fi is now
# trusted. A done record from when it was untrusted (turned on) is decided fresh: turned off.
reset; select_node "$HOME_IP"; printf 'exit_node=home-box\n' > "$WORK/conf/config"; printf 'Airport Free WiFi\nHome Wi-Fi\n' > "$WORK/conf/trusted.txt"
printf '%s\ndone\n%s\n\n0\n\n0\n' "$(legacy_key "Airport Free WiFi" 10.0.0.1)" "$HOME_IP" > "$WORK/conf/last-wifi"
run "Airport Free WiFi" 10.0.0.1
check "record from the version before, done, last config line moved to the start of trusted.txt: turned off" \
  "$(calls)|$(sel)|$(st 2)" "set --exit-node=;||done"
# Opus round 11, NOTE 1: the older form is matched on the Wi-Fi name and router too, not the checksum
# alone. A hand change recorded on trusted Home Wi-Fi doesn't carry to untrusted Airport Free WiFi,
# nor to Home Wi-Fi on another router.
reset; printf '%s\nmanual\nnone\n\n%s\n\n0\n' "$(legacy_key "Home Wi-Fi" 192.168.1.1)" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Airport Free WiFi" 10.0.0.1
check "record from the version before, hand change on other Wi-Fi: not carried, turned on" \
  "$(calls)|$(st 2)" "set --exit-node=$HOME_IP;|done"
reset; printf 'exit_node=home-box\n' > "$WORK/conf/config"; printf '# none trusted\n' > "$WORK/conf/trusted.txt"
printf '%s\nmanual\nnone\n\n%s\n\n0\n' "$(legacy_key "Home Wi-Fi" 192.168.1.1)" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Home Wi-Fi" 192.168.9.1
check "record from the version before, hand change, same name on another router: not carried, turned on" \
  "$(calls)|$(st 2)" "set --exit-node=$HOME_IP;|done"
# The same on trusted Wi-Fi, where a kept hand change has no time limit: a hand pick of "on" made
# elsewhere would stay on. Decided fresh: turned off.
reset; select_node "$HOME_IP"
printf '%s\nmanual\n%s\n\n%s\n\n0\n' "$(legacy_key "Airport Free WiFi" 10.0.0.1)" "$HOME_IP" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Home Wi-Fi" 192.168.1.1
check "record from the version before, hand pick on other Wi-Fi, now trusted Wi-Fi: not carried, turned off" \
  "$(calls)|$(sel)|$(st 2)" "set --exit-node=;||done"
reset; select_node "$HOME_IP"
printf '%s\nmanual\n%s\n\n%s\n\n0\n' "$(legacy_key "Home Wi-Fi" 192.168.9.1)" "$HOME_IP" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Home Wi-Fi" 192.168.1.1
check "record from the version before, hand pick, trusted name on another router: not carried, turned off" \
  "$(calls)|$(sel)|$(st 2)" "set --exit-node=;||done"
# Sol round 12, BLOCKER 1 / Opus round 12, NEW 1: a hand change made after the version before wrote a
# done record, before this version's first check, is kept (the exit node differs both from what it
# left and from any change it was watching for); decided fresh, it was undone.
reset; select_node ""
printf '%s\ndone\n%s\n\n0\n\n0\n' "$(legacy_key "Airport Free WiFi" 10.0.0.1)" "$HOME_IP" > "$WORK/conf/last-wifi"
run "Airport Free WiFi" 10.0.0.1
check "record from the version before, done (turned on), then turned off by hand: kept" \
  "$(calls)|$(sel)|$(st 2)|$(st 1 | grep -c '|config:.*;trusted:')" "||manual|1"
reset; select_node "$HOME_IP"
printf '%s\ndone\nnone\n\n0\n\n0\n' "$(legacy_key "Home Wi-Fi" 192.168.1.1)" > "$WORK/conf/last-wifi"
run "Home Wi-Fi" 192.168.1.1
check "record from the version before, done on trusted Wi-Fi (left off), then picked by hand: kept" \
  "$(calls)|$(sel)|$(st 2)" "|$HOME_IP|manual"
# But a change net-guard was still watching for that lands late is its own, not a hand change: a
# failed turn-off from when Home Wi-Fi was trusted, its line then moved to the end of config (same
# joined checksum, no longer trusted), and the turn-off lands. Decided fresh: turned on.
reset; printf 'exit_node=home-box\nHome Wi-Fi\n' > "$WORK/conf/config"; printf '# Old Cafe\n' > "$WORK/conf/trusted.txt"
printf '%s\nfailed\n%s\n\n0\nnone\n%s\n' "$(legacy_key "Home Wi-Fi" 192.168.1.1)" "$HOME_IP" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Home Wi-Fi" 192.168.1.1
check "record from the version before, failed turn-off lands late after a line moved: decided fresh, turned on" \
  "$(calls)|$(sel)|$(st 2)" "set --exit-node=$HOME_IP;|$HOME_IP|done"
# The same with an unsure record (it stopped retrying). Its watch time came from the date and can't be
# verified, so kept, the watch would be dropped and the late turn-off taken as a hand change: left off
# on Wi-Fi that is no longer trusted. It isn't kept: decided fresh, turned on.
reset; printf 'exit_node=home-box\nHome Wi-Fi\n' > "$WORK/conf/config"; printf '# Old Cafe\n' > "$WORK/conf/trusted.txt"
printf '%s\nunsure\n%s\n\n0\nnone\n%s\n' "$(legacy_key "Home Wi-Fi" 192.168.1.1)" "$HOME_IP" "$(date +%s)" > "$WORK/conf/last-wifi"
run "Home Wi-Fi" 192.168.1.1
check "record from the version before, unsure turn-off lands late after a line moved: decided fresh, turned on" \
  "$(calls)|$(sel)|$(st 2)" "set --exit-node=$HOME_IP;|$HOME_IP|done"
# A dry run reads it the same way and writes nothing.
reset; select_node "$HOME_IP"
printf '%s\nmanual\n%s\n\n%s\n\n0\n' "$(legacy_key "Home Wi-Fi" 192.168.1.1)" "$HOME_IP" "$(date +%s)" > "$WORK/conf/last-wifi"
before=$(cksum < "$WORK/conf/last-wifi"); dry "Home Wi-Fi" 192.168.1.1
check "record from the version before, dry run: leave, state untouched" \
  "$(grep -c 'would=leave' "$WORK/dry")|$([ "$(cksum < "$WORK/conf/last-wifi")" = "$before" ] && echo same)" "1|same"

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
