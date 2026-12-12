# G95NC Switcher

A Mac menu bar app that switches a **Samsung Odyssey Neo G9 57"** (model G95NC) between your Mac and your PC,
including the monitor's split screen. No reaching for the buttons under the monitor.

<img src="docs/images/settings-monitor.png" width="420" alt="The Monitor page in Settings: each input of the monitor with a menu saying what is plugged into it">

| Mode | What the monitor shows |
|---|---|
| **Work** | Your Mac on both halves |
| **Personal** | Your PC, full screen |
| **Mixed** | PC on the left, Mac on the right |

You can change these and add your own. While the PC has the whole monitor, the app unplugs the Mac's monitor
screens in software, so your windows move to the laptop instead of sitting on screens you can't see. Back in
Work, it plugs them in again and puts the windows back where they were.

A switch takes from about 7 seconds to over 30. Most of that is the monitor and macOS finding each other again.

> **Unofficial.** Not affiliated with or endorsed by Samsung or BetterDisplay. It sends commands Samsung doesn't
> document. Use it at your own risk, and read [Known limits](#known-limits) first.

## What you need

- **The monitor:** G95NC / LS57CG95x with **firmware 1009.2** for the split screen. On 1008.2 only full-screen
  switching is possible, and the app's 1008.2 profile hasn't been tried on a real monitor. Other models aren't
  supported; the app won't send them anything.
- **A direct cable** from the Mac to the monitor (USB-C or Thunderbolt to HDMI). Commands travel over it, and
  docks usually block them. A second connection through a dock is fine as the other half.
- **An Apple silicon Mac with a built-in screen**, macOS 13 or later. Only an M1 Max MacBook Pro on macOS 26 has
  been tested. Intel Macs haven't.
- **[BetterDisplay](https://github.com/waydabber/BetterDisplay)** and its
  [command-line tool](https://github.com/waydabber/betterdisplaycli). Unplugging the Mac's screens uses
  BetterDisplay **Pro** (paid). With the free version, choose *Mirror them onto the laptop screen* or
  *Leave them alone* in Settings > Monitor.

The PC needs nothing installed.

## Install

1. Install BetterDisplay and its command-line tool, and open BetterDisplay once:

   ```bash
   brew install --cask betterdisplay
   ```

   ```bash
   brew install waydabber/betterdisplay/betterdisplaycli
   ```

2. Build the app. You need Xcode or its Command Line Tools (`xcode-select --install`):

   ```bash
   git clone https://github.com/tdk1007/g95nc-switcher.git
   ```

   ```bash
   cd g95nc-switcher && G95NC_INSTALL=1 app/scripts/bundle.sh
   ```

   This puts **G95NC Switcher** in your Applications folder and opens it. An app you build yourself isn't
   blocked by macOS.

## First run

1. **Settings opens on the Monitor page.** Say what's plugged into each input, or press *These are right*.
   Nothing is sent to the monitor until you've done this.
2. **Allow Accessibility** when macOS asks. The app needs it to move windows back; without it, switching still
   works.
3. Check your monitor's firmware in its own menu. For 1008.2, pick that profile in Settings > Advanced.
4. Save your work, then pick a mode from the menu bar icon. Keep the laptop open for the first try.

## My screens didn't come back

The laptop's own screen is never turned off. Try these in order, checking after each one:

1. Pick **Work** from the app's menu. If it's already on Work, choose **Put Mac windows back in place**.
2. Unplug the monitor's cable from the Mac, and the dock if you use one. Wait ten seconds and plug them back in.
3. Ask BetterDisplay to reconnect everything:

   ```bash
   betterdisplaycli perform --connectAllDisplays
   ```

4. Log out and back in, or restart the Mac.

If the monitor itself shows the wrong input, use its own buttons. The app can't lock you out of them.

**Quitting, crashing or uninstalling while the PC is showing** leaves the Mac's monitor screens unplugged.
*Quit* offers to plug them back in first. After a crash, open the app again and pick Work. Before you uninstall,
switch to Work.

## Known limits

- **A dock can lose its screen.** On the test setup (Dell WD19TB), the dock's half sometimes comes back as a
  nameless low-resolution screen after switching to the PC, and the next switch to the Mac can then leave the
  Mac without its monitor screens. Replugging the dock and cable usually brings them back, sometimes only after a few
  tries. The app is meant to warn you when it sees this. The cause isn't known yet.
- **Picture-in-picture confuses the split.** If it was the last layout used, the monitor brings it back instead
  of side by side. The app backs out and asks you to turn on side by side once with the monitor's buttons.
- **The PC can't start a switch by itself** yet, except through [automatic switching](app/docs/AUTO-SWITCH.md).
- **HDMI 3** works as half of a split, not full screen.
- **Two G95NC monitors** on one Mac aren't supported. The app refuses to switch.
- **The laptop must be open** for its screens to be unplugged. With the lid closed, the app switches the monitor
  and leaves the Mac's screens alone.

### Tested with

Firmware 1009.2, BetterDisplay 5.3.3 Pro, macOS 26.4, M1 Max MacBook Pro, HDMI 2 direct, HDMI 1 through a Dell
WD19TB, and a Windows PC on DisplayPort.

## More ways to switch

- **Shortcut:** record one in Settings > General. It toggles between two modes from any app.
- **Scenes:** a mode plus a Shortcut, an app or a command. Scenes can run commands on your Mac, so only add
  ones you understand.
- **Terminal:** `"/Applications/G95NC Switcher.app/Contents/MacOS/g9" work`. `g9 --help` lists the rest.
- **Links:** `g95nc://switch/work`, for Shortcuts or a Stream Deck. Off until you turn them on in
  Settings > Advanced, because any web page can open a link. A link to a scene always asks first.
- **Automatically,** when the Mac or PC wakes: [app/docs/AUTO-SWITCH.md](app/docs/AUTO-SWITCH.md).

## Reporting a problem

Choose **Status… > Save diagnostics snapshot** in the menu and attach the newest file from
`~/Library/Logs/g95nc-diag`. Serial numbers, full display ids, web addresses and your name are left out, but
read it before you post. The plain log (`~/Library/Logs/g95nc-app.log`) isn't cleaned.

The app sends nothing anywhere unless you enter a web address under Settings > Advanced. The titles and positions
of windows on the monitor are kept in a file only your account can read, so they can be put back.

## Uninstall

Switch to Work, turn off *Open at login* in Settings, quit, and delete the app. To remove its data too, delete
`~/.config/g95nc`, `~/Library/Application Support/G95NC`, and the `g95nc` files in `~/Library/Logs`.

## More

- [docs/HOW-IT-WORKS.md](docs/HOW-IT-WORKS.md): the monitor's commands, and what differs between firmware versions
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md)
- [app/README.md](app/README.md): how the app is built, tested and configured
- [mac/README.md](mac/README.md): the older shell script and SwiftBar menu
- [windows/](windows/README.md) and [arduino/](arduino/): experiments that don't work yet
- [CHANGELOG.md](CHANGELOG.md)

## Credits

[mwd102/g95nc-ddc](https://github.com/mwd102/g95nc-ddc) decoded the split-screen commands.
[ema987/g95nc-ddc-app](https://github.com/ema987/g95nc-ddc-app) is another app built on them, and it also runs on
Windows and Linux.
[BetterDisplay](https://github.com/waydabber/BetterDisplay) does the talking to the monitor, and
[m1ddc](https://github.com/waydabber/m1ddc) showed how to do it without. Built with help from Claude, an AI
assistant.

[MIT license](LICENSE)
