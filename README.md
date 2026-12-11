# net-guard

Turns your Tailscale exit node on when your Mac joins Wi-Fi you don't trust, and off again when you're back on Wi-Fi you do.

Coffee shop, airport, hotel: your traffic goes through your own machine at home. Home or office: straight out at full speed. You don't have to remember to flip it.

macOS only. One bash script and a LaunchAgent.

## What it does

When macOS reports a connection change, and every 2 minutes, it reads the Wi-Fi name and checks it against your trusted list.

- **Trusted Wi-Fi:** your exit node off.
- **Any other Wi-Fi:** your exit node on.
- **Wi-Fi name can't be read:** treated as untrusted.
- **Exit node is offline** (as Tailscale reports it): it doesn't point traffic at it (that cuts your internet), warns you once, and switches over when Tailscale reports it back. If it goes offline while in use, it turns it off the same way. This is best effort: Tailscale saying a machine is online doesn't prove traffic gets through it.
- **You change it by hand:** it leaves your change alone until you leave that Wi-Fi or edit your settings. If you turn the exit node off on untrusted Wi-Fi, it tells you once that you're not protected. If you pick your exit node while Tailscale reports it offline, it tells you once that your internet may be cut. It never turns off an exit node other than the one in your config, and it only turns yours on when Tailscale shows no exit node selected. Tailscale's automatic exit node mode counts as your choice: it's left alone.
- **A different Wi-Fi that looks the same** (same name, or both hidden, and the same router address): it goes by the router's hardware address too, so your hand change doesn't carry over. If that address can't be read, or the Wi-Fi name is hidden, a hand change on untrusted Wi-Fi lasts at most an hour, then it decides again. The hour is timed on the Mac's own clock, which keeps counting while it sleeps and doesn't move when the date is changed; restarting the Mac ends it. If macOS won't give the startup's id (`sysctl kern.bootsessionuuid`), nothing can be timed, so it decides again at the next check.
- **Tailscale not running or logged out:** it changes nothing and checks again later.
- **Your exit node can't be used** (renamed, removed, or no longer approved as an exit node): it changes nothing and tells you once. If your internet stops, turn the exit node off in the Tailscale menu.
- **Not on Wi-Fi** (Ethernet, cellular, Wi-Fi off): it does nothing.

Each decision is one line in `~/Library/Logs/net-guard.log`, plus a macOS notification when it changes something or can't (see step 4 below: macOS may drop those until you allow them).

## What you need

- macOS 14 or later to read Wi-Fi names. On older versions every Wi-Fi counts as untrusted.
- The Tailscale app (from tailscale.com or the Mac App Store). Homebrew's `tailscale` on its own can't use exit nodes on macOS.
- `python3`. It comes with Apple's Command Line Tools: `xcode-select --install`.
- A machine on your tailnet set up as an exit node and approved in the admin console ([Tailscale's guide](https://tailscale.com/kb/1103/exit-nodes)).

## Install

```bash
git clone https://github.com/sagespence/net-guard.git
cd net-guard
./install.sh
```

If it finds a record left by an early, unreleased version of net-guard, it asks whether to keep an exit node you picked by hand there or let net-guard decide from your settings. With no answer (Return) it decides from your settings. With no terminal to ask, it stops before changing anything; run it in Terminal to answer. A kept hand pick follows the hour limit above, counted from net-guard's first check after the install (if the Mac's clock can't be read at that check, it ends there). If that record changes while the installer runs (the running copy wrote a new one), it asks again; with no terminal it puts the previous install back and stops. Ctrl-C after the running copy is unloaded also puts the previous install back.

It does nothing until you set your exit node. Then:

1. Put your exit node in `~/.config/net-guard/config`:
   ```
   exit_node=my-exit-node
   ```
   Use its machine name, full name or Tailscale IP from `tailscale status`.
2. Put the Wi-Fi names you trust in `~/.config/net-guard/trusted.txt`, one per line, spelled exactly as macOS shows them. Lines starting with `#` are ignored. Trust goes by name alone: anyone can name their Wi-Fi the same as yours.
3. Let scripts read Wi-Fi names. Recent macOS versions hide them until you run:
   ```bash
   sudo ipconfig setverbose 1
   ```
   This turns on extra connection logging for the whole Mac and stays on after restarts. To undo it: `sudo ipconfig setverbose 0`. Without it macOS may show Wi-Fi names as hidden, and a hidden name counts as untrusted.
4. Check that notifications show. The installer sends a test one titled "Net Guard". macOS shows notifications from scripts under the name Script Editor, and if Script Editor isn't allowed to notify they are dropped without any error. If you didn't see the test, open System Settings > Notifications > Script Editor and turn on Allow notifications. To test again:
   ```bash
   osascript -e 'display notification "test" with title "Net Guard"'
   ```
   Until then the warnings (exit node offline, not protected, can't manage your exit node) only go to the log. This test is a script run from your own session. net-guard's warnings come from its background job, and the installer doesn't check that those show too: the first real warning is that check, and every warning is also in the log.

## Check it

See what it would do on the Wi-Fi you're on now, without changing anything:

```bash
NET_GUARD_DRY=1 ~/.local/bin/net-guard.sh
```

```
DRY wifi=Home Wi-Fi router=192.168.1.1 trusted=yes exit-node-now=none home-box=online would=keep
```

If it shows `wifi=unknown Wi-Fi (name hidden)`, step 3 hasn't taken effect, or macOS is hiding names another way.

Run the tests (they use stand-ins for `tailscale` and the macOS Wi-Fi commands, so nothing on your Mac changes):

```bash
bash tests/run.sh
```

The test script first runs a deliberately broken copy of net-guard and stops if the tests don't catch it, so a broken test setup can't report all green.

The `NET_GUARD_*` settings in the script header are for testing. Don't set them for your whole Mac (for example with `launchctl setenv`): `NET_GUARD_DRY` would switch net-guard off.

## Uninstall

```bash
./uninstall.sh
```

The exit node stays however it was last set. Your config folder and log stay where they are. If you ran `sudo ipconfig setverbose 1` only for net-guard, undo it with `sudo ipconfig setverbose 0`.

## Limits

- Wi-Fi only. Ethernet and cellular are left alone. If Wi-Fi and Ethernet are both connected, it still goes by the Wi-Fi, even though your traffic may leave by Ethernet.
- Trust goes by Wi-Fi name alone. Someone who names their Wi-Fi the same as your home Wi-Fi gets treated as trusted.
- Some hotel and airport Wi-Fi makes you log in on a web page first. If that page won't load, turn the exit node off in the Tailscale menu, log in, then turn it back on.
- An exit node adds a hop. Expect slower speeds on untrusted Wi-Fi.
- It checks when macOS reports a change, and every 2 minutes. Usually that's a few seconds after joining new Wi-Fi, but macOS can skip a report, so it can take up to about 2 minutes. Until then traffic goes out directly.
- The exit node is a setting for the whole Mac, so it applies to all traffic, not only the Wi-Fi.
- If you change `exit_node` in your config while the old one is in use, the old one stays on. Turn it off in the Tailscale menu. If you edit your config or trusted list while net-guard is about to make a change, it skips that change and uses your new settings at the next check.
- Right before each change it reads the Wi-Fi, then Tailscale, then the Wi-Fi once more, and skips the change if you picked a different exit node or the Mac joined other Wi-Fi in between. Tailscale can't make a change only if the setting is still what was read, so two short gaps are left. An exit node you pick in the fraction of a second (about a tenth here) between the Tailscale read and the change can be replaced; pick it again and it stays. Joining other Wi-Fi in the fraction of a second around the last Wi-Fi read is only seen at the next check. Reading Tailscale last instead would leave a Wi-Fi gap as long as Tailscale takes to answer.
- If Tailscale doesn't confirm a change in time, net-guard reads it again right away and then up to 3 more times, 2 seconds apart, all within 30 seconds. If the change still isn't showing, net-guard remembers it. If Tailscale later shows exactly that change, it is taken as net-guard's own change going through late, even if you made that same change by hand in between. It watches for this while it keeps retrying the change, and for 10 minutes after it stops retrying (for example because the exit node went offline or came back, or after the second try below), timed like the hour above. If macOS won't give the startup's id, that watch ends at once, so a change that goes through late is taken as yours. If the change went through after those reads (or Tailscale couldn't be read) and you undo it by hand before the next check, net-guard can't tell your undo from a change that never went through, so it makes the change again once. If Tailscale doesn't confirm that second try either, net-guard stops changing the exit node on that Wi-Fi and tells you; undo it again and it stays.
- If Tailscale is slow, one change can take about 50 seconds (up to 20 for the change, 30 for reading it back), so its notification can come after you've joined other Wi-Fi. The next check goes by the Wi-Fi you're on then.
- It reads which exit node you selected with `tailscale debug prefs`. If a Tailscale update changes that command's output, net-guard changes nothing and tells you once.
- The log has your Wi-Fi names, router addresses, Tailscale machine names and Tailscale addresses. Remove them before pasting it into an issue.

## License

MIT
