# G95NC Switcher: how the app is built

For using the app, start with the [main README](../README.md). This page is for people who want to change it,
script it or add a monitor profile. The app and the older `mac/g95nc.sh` share a lock, so they never switch at
the same time.

## In one paragraph

The app does what `g95nc.sh` does, in the same order, with the same checks: plug the Mac's parked inputs
back in, find the cable that answers DDC, change the layout and panes, read every change back and retry
once, park whatever the new mode doesn't show, and put windows back. Two things are new. First, what the
monitor does is **data, not code**: a JSON profile per model and firmware. Second, it can be **driven
from outside**: menu, CLI, `g95nc://` URLs, Shortcuts, all calling one engine.
It's tested against a simulated monitor that misbehaves the way the real one does.

## Build and try it (no monitor needed)

```bash
cd app && swift build && swift test
```

```bash
.build/debug/g9 --mock=personal work
```

`--mock` runs against the simulated monitor and prints the DDC writes the real switch would send. It
never touches the real monitor, lock or park record. Other start states: `work`, `mixed`,
`single-hdmi2`, `pip`. Flakiness knobs: `--stale 3,4` (those reads echo the previous reply),
`--ignore-pane-writes 1`, `--ignore-input-writes 1`, `--dock-late 11`, `--dock-never`, `--asleep`. Add
`-v` to see the log.

```bash
scripts/bundle.sh
```

Builds `app/dist/G95NC Switcher.app` with the `g9` CLI inside (`Contents/MacOS/g9`). Building
doesn't install, launch or register anything (see [URL scheme](#url-scheme)).

```bash
G95NC_INSTALL=1 scripts/bundle.sh
```

Builds, quits the running app, installs it as `/Applications/G95NC Switcher.app`, registers its URL scheme
and opens it.

```bash
G95NC_RELEASE=1 scripts/bundle.sh
```

Builds the zip to publish, `app/dist/G95NC-Switcher-<version>.zip`. It's signed ad hoc (or with a Developer ID
if you name one), never with a personal development certificate, whose name can include its owner's email. The
script refuses to make the zip if your home folder's path is inside the app.
 The menu's **Open at login** item starts it at login (System Settings → General → Login
Items).

## Layout

| Target | What |
|---|---|
| `G9Core` | Profiles, config, commands, the switch engine (`Switcher`), stale-read guard, safety filter, lock, park record, DDC/CI packets. Foundation only. |
| `G9Mock` | Simulated monitor, screens, windows and a virtual clock (a 40-second switch runs in microseconds). |
| `G9Mac` | The real Mac: BetterDisplay CLI transport, native IOAVService transport (experimental), CoreGraphics screens, window save/restore, mirror parking, notifications, scene actions, webhook, diagnostics. |
| `g9` | CLI front end. |
| `G95NCSwitcher` | Menu bar app, URL scheme, App Intents. |
| `profiles/` | One JSON file per monitor model and firmware. |

## Monitor profiles

`profiles/samsung-g95nc-1009.2.json` and `-1008.2.json` describe the monitor:

- **VCP codes:** input `0x60`, layout `0xE2`, panes `0xE3` (missing on 1008.2, so no split there)
- **Read-back maps:** HDMI 1 reads `0x05` or `0x11`
- **Ranges:** a layout read must be `0x39xx`; pane bytes must be source codes
- **Layout states and quirks:** "the split write recalls the last layout", PIP blocks the split, right
  pane first, reinitialize the direct cable after a split
- **Timings:** 4 s between pane writes, how long macOS takes to drop and re-add the monitor
- **Safety:** codes that are never written (`F1`, `E7`, `E1` glitch this monitor) and writes that need
  confirmation (`E2=0x10`, PIP)

A profile for another monitor is a new JSON file; drop it in
`~/Library/Application Support/G95NC/profiles/` and name it in the config. Profiles hold no serials or
UUIDs.

## Config

**Settings… in the menu edits all of this** (tabs: General, Monitor, Modes, Scenes, Automatic, Advanced) and
saves it automatically, after checking it. The file underneath is
`~/.config/g95nc/config.json` (see [examples/config.json](examples/config.json)). Without it, the app
reads the old `~/.config/g95nc.conf` (the `G95NC_*` lines), so an existing setup carries over.
`g9 config` shows what it read without talking to the monitor.

- `wiring`: which input is the Mac's direct cable, its dock, and the PC. Work, Personal and Mixed are
  built from this. Until it's set, the app refuses to switch a real monitor.
- `links`: `"on"` lets `g95nc://` links switch the monitor. Off by default.
- `modes`: override or add modes. `split` takes `left`/`right` inputs; `single` takes an `input` or a
  raw `0x60` value.
- `toggle`: `[a, b]`. b showing → a, otherwise → b. Default `["work", "personal"]`.
- `parking`: `disconnect` (BetterDisplay Pro), `mirror` or `off`.
- `scenes`: a name, an optional mode, and actions (`shortcut`, `shell`, `open`), `before` or `after`
  (the default) the switch. After-actions are skipped if the switch fails.
- `events.webhook`: POST each switch event as JSON (started, finished, failed, busy, unparked). For
  example, a Home Assistant webhook.
- `transport`: `betterdisplay` (default), `native` (experimental), `mock`.
- `auto`: optional automatic switching when the Mac or the PC boots or wakes (off by default). Rules as
  data (`trigger` → `action`, with time windows and guards), a countdown with Cancel, and a reason logged
  for every decision. See [docs/AUTO-SWITCH.md](docs/AUTO-SWITCH.md), which includes Windows Task
  Scheduler steps.

## Commands

| Where | How |
|---|---|
| Menu bar | Each mode, scenes, Bring Mac windows back, Status… (with Copy as JSON and Save diagnostics snapshot), Settings… |
| Keyboard | A system-wide shortcut for Toggle, set in Settings (stored in the app's preferences; needs no extra permission) |
| CLI | `g9 work`, `g9 switch game`, `g9 toggle`, `g9 unpark`, `g9 status --json`, `g9 mode`, `g9 diag`, `g9 event pc-wake [--dry-run]`, `g9 sensors`, `g9 get 0x60`, `g9 set 0x10 50` |
| URL | `g95nc://switch/work`, `g95nc://scene/game`, `g95nc://toggle`, `g95nc://unpark`, `g95nc://status` (copies JSON to the clipboard), `g95nc://event/pc-wake` (a trigger for the automatic rules) |
| Shortcuts | "Open URL" with a `g95nc://` link, or "Run Shell Script" with `g9 …`. App Intents (switch, toggle, unpark, status) are in the code, but Shortcuts only lists them in an Xcode-built app (SwiftPM doesn't extract their metadata). |

`g9 set` goes through the profile's safety list: never-write codes are refused, and confirm-codes need
`--confirm`.

### URL scheme

Any web page can open a `g95nc://` link, so links do nothing until they're turned on in Settings > Advanced
(`g95nc://settings` always works), and a link to a scene asks first. `scripts/bundle.sh` also unregisters the
built app from Launch Services unless you run it with `G95NC_REGISTER=1`.

## Transports

- **betterdisplay** (default): the same `betterdisplaycli` calls as `g95nc.sh`. Parking needs
  BetterDisplay Pro.
- **native** (experimental, no BetterDisplay at all): DDC straight over Apple silicon's IOAVService, as
  m1ddc does. Replies echo the VCP code they answer, so a stale reply for another code is rejected exactly
  instead of guessed. Each monitor connection (`dispextN` in the IO registry) is paired with its macOS
  screen by the EDID vendor, product and serial both report (`g9 screens` shows the pairing, read-only).
  Parking turns screens off and on with SkyLight's `CGSConfigureDisplayEnabled` (what BetterDisplay's
  soft-disconnect uses), for the login session only, never the built-in screen; the ids of screens it
  turned off are kept in `native-parked.json` so they can be turned back on. The reinitialize after a split
  is the same off/on. Parking done by one transport should be undone by the same one.
- **mock**: the simulated monitor.

## Display changes

In the app, CoreGraphics reports display changes as events (the CLI helper never got these callbacks,
which is why it polled). The waits also check a snapshot every 100 ms, so the CLI still works. The log's
`monitor re-added after …s (N display events)` line shows whether events arrived.

## Signing and Accessibility

Moving windows needs Accessibility permission, which macOS ties to the app's code signature. The default
ad-hoc signature changes with every build, so macOS asks again after each rebuild. To make the permission
stick, sign every build with the same identity:

1. **Free:** Keychain Access → Certificate Assistant → Create a Certificate → type "Code Signing", e.g.
   "G95NC Local". Then `G95NC_SIGN_IDENTITY="G95NC Local" scripts/bundle.sh`. It works on that Mac only.
2. **Distribution:** an Apple Developer ID certificate plus notarization (`notarytool`). Users don't get
   Gatekeeper warnings, and the permission survives updates. Needed for a Homebrew cask.

`scripts/bundle.sh` picks a stable identity by itself when the keychain has one (Developer ID
Application, then Apple Development, then "G95NC Local"), and signs ad hoc only when there's none.
`G95NC_SIGN_IDENTITY` overrides it (`-` forces ad hoc).

Keep the bundle id (`io.github.g95nc-switcher`) and the install path the same.

## Status

- **Run on a real monitor** (firmware 1009.2, through BetterDisplay): Work and Personal, parking, window
  restore. See [Known limits](../README.md#known-limits) for the dock fault this turned up.
- **Tested only against the simulated monitor:** automatic switching, scenes, the 1008.2 profile, recovery from
  screens that don't come back.
- **Experimental:** the native transport. Reading the monitor works; parking with it hasn't been tried on a real
  monitor.
- **Not built:** the HTTP API, and App Intents registration (needs an Xcode project or a metadata step).
