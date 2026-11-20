# Setting up the Mac

## 1. Cables

The Mac sends every command over **one direct cable** to the monitor: USB-C or Thunderbolt to HDMI,
no dock or hub in between. Docks usually don't pass DDC/CI through, so commands sent over them are lost.

The default settings assume this wiring:

| Monitor input | Connected to | Role |
|---|---|---|
| HDMI 1 | the Mac through a dock | `G95NC_DOCK` (left half in Work) |
| HDMI 2 | the Mac, direct cable | `G95NC_DIRECT` (right half in Work, carries the commands) |
| DisplayPort | the PC | `G95NC_PC` (Personal) |

Only one Mac cable? Set `G95NC_DOCK=` (empty), and `G95NC_DIRECT` to the input that cable is in if it
isn't HDMI 2. Work is then that cable full screen.

## 2. Firmware

Check the monitor's firmware version in its on-screen menu (look under Support or Information). Split screen (Work's default and Mixed)
needs **1009.2** or later. On 1008.2, add `G95NC_WORK_MODE=single` to the config and skip Mixed.
See [HOW-IT-WORKS.md](HOW-IT-WORKS.md#firmware) for details and tips on updating.

## 3. Get the files

Clone the repo or download a release zip, put the folder somewhere permanent, e.g.
`~/Applications/g95nc-switcher`, and open Terminal in it (`cd ~/Applications/g95nc-switcher`). The commands
below run from there. The menu bar plugin and the G9 Toggle app point at the folder's
location, so if you move it later, run the installer again.

## 4. Configure (only if your wiring differs)

```bash
mkdir -p ~/.config && cp mac/g95nc.conf.example ~/.config/g95nc.conf && open -e ~/.config/g95nc.conf
```

Check what the script will do. This doesn't talk to the monitor:

```bash
mac/g95nc.sh config
```

## 5. Install

See what would happen first. Nothing is changed and nothing is sent to the monitor:

```bash
mac/install.sh --dry-run
```

Then install:

```bash
mac/install.sh
```

The installer:

1. Installs **BetterDisplay**, **betterdisplaycli** and **SwiftBar** with Homebrew if they're missing.
   Without Homebrew it prints the download links and stops.
2. Links the menu bar plugin (`mac/swiftbar/g95nc.10m.sh`) into SwiftBar's plugin folder
   (default `~/Library/Application Support/SwiftBar/Plugins`).
3. Starts SwiftBar at login with `~/Library/LaunchAgents/io.github.g95nc-switcher.swiftbar-login.plist`.
4. Builds `~/Applications/G9 Toggle.app`, which runs `g95nc.sh toggle`, and gives it its icon.
5. Compiles the display helper (`mac/bin/g95nc-displays`, needs the Xcode Command Line Tools).
6. Starts BetterDisplay and SwiftBar, prints your settings, then runs `g95nc.sh status`
   (reads only; doesn't switch anything).

The first time, macOS may ask you to allow BetterDisplay and SwiftBar, and SwiftBar may ask for its
plugin folder. BetterDisplay needs to stay running: `betterdisplaycli` talks to the app, and the script
starts it if it isn't running.

The first switch to Personal asks for **Accessibility** permission for the app that ran it (SwiftBar,
G9 Toggle or Terminal): System Settings → Privacy & Security → Accessibility. That's what lets Work put
your windows back. Without it everything else works; the windows just stay on the laptop.

Parking (unplugging the Mac's inputs in software while the PC is on screen) needs BetterDisplay **Pro**.
Without Pro, add `G95NC_PARK=mirror` (or `off`) to `~/.config/g95nc.conf`.

A good `status` looks like this:

```
tagID:  16
input:  HDMI 1 (dock)
layout: PBP (0x3901)
panes:  left HDMI 1, right HDMI 2
mode:   work
work:   pbp
```

## 6. Use it

- Click the menu bar icon: **Toggle**, **Work**, **Personal**, the Mixed item, **Status…** and **Open log**.
- The icon: laptop = Work, desktop = Personal, split rectangle = Mixed, warning = no reply.
- `G9 Toggle.app` does Toggle in one click (Spotlight: "G9 Toggle").
- A switch takes roughly 8–25 s; in Work your windows are usually back within a second or two.
  Picking the mode you're already in does nothing.
- **Bring Mac windows back** plugs the Mac's inputs back in without switching the monitor.

## Uninstall

Preview, then remove the plugin link, the login item and G9 Toggle.app:

```bash
mac/install.sh --uninstall --dry-run
```

```bash
mac/install.sh --uninstall
```

That leaves BetterDisplay, SwiftBar, betterdisplaycli, your config and the log. Remove those by hand
if you don't use them for anything else:

```bash
brew uninstall --cask betterdisplay swiftbar
```

```bash
brew uninstall betterdisplaycli
```

```bash
rm -f ~/.config/g95nc.conf ~/Library/Logs/g95nc.log
```
