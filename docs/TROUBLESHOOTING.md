# Troubleshooting

Start with these two. Neither changes anything on the monitor:

```bash
mac/g95nc.sh config
```

```bash
mac/g95nc.sh status
```

The log is `~/Library/Logs/g95nc.log`; every command sent to the monitor is in it.

## "No G95NC connection answers DDC"

The Mac couldn't get a reply over any of its connections to the monitor.

- **Is there a direct cable?** Commands only get through a cable that goes straight from the Mac to the
  monitor. A dock or hub usually blocks them. `G95NC_DIRECT` should name the input that cable is in.
- **Is BetterDisplay running?** The script starts it, but the first start can take a few seconds.
  Try `status` again.
- **Just updated the firmware?** Unplug and replug the direct HDMI cable. After an update, macOS didn't see
  that cable again until it was reseated.
- **DDC/CI setting:** if the monitor's menu has one, make sure it's on.
- `betterdisplaycli get --identifiers` lists what BetterDisplay sees. The monitor shows up once per cable,
  named "Odyssey G95NC". If you know which tagID works, pin it with `G95NC_TAG=<id>`.

## "Monitor remembered PIP"

Picture-in-picture was the last split layout used, so the "turn on split" command brought PIP back. No
command gets from PIP to side-by-side, so the script turned the split off again. Fix it once by hand: on
the joystick, **PIP/PBP → PBP, 2 screens**. Then press Work again. From then on Work works until someone
uses PIP again.

## "Work: the monitor doesn't answer PBP reads"

The split-screen commands need firmware 1009.2 or later (see
[HOW-IT-WORKS.md](HOW-IT-WORKS.md#firmware)). Until then, use full-screen Work:
add `G95NC_WORK_MODE=single` to `~/.config/g95nc.conf`. Mixed won't work either.

## "Work: monitor didn't switch" / "Work: panes read …, wanted …"

The monitor didn't report the expected state after two tries.

- The monitor may still have been re-syncing. Wait 20 seconds and try again.
- Check the wiring with `mac/g95nc.sh config`: a pane set to an input with nothing plugged in still
  switches, but you'll see "no signal".
- If writes keep failing right after a layout change, raise `G95NC_SETTLE` (seconds after each pane change,
  default 4).
- Try the other BetterDisplay method: `G95NC_FEATURE=ddcAlt`.

## The menu bar icon shows a warning triangle

The last check got no reply. Click **Status…** in the menu to see why. The icon refreshes every 10 minutes
and after every click. If there's no icon at all, check that SwiftBar is running and its plugin folder
contains `g95nc.10m.sh`.

## It's slow

Roughly **8–25 seconds** per switch is expected. Every layout change makes the monitor re-sync and macOS
drop and re-add the display (4–13 s), then the script talks to the monitor again and checks the result.
The log has millisecond timestamps and a `done <mode> (N s)` line for each switch.

## "Still switching, try again in a few seconds"

Another switch is still running (only one runs at a time). Wait for its notification and click again.

## Windows didn't come back after Work

- Allow the app that ran the switch (SwiftBar, G9 Toggle, Terminal) under System Settings → Privacy &
  Security → Accessibility.
- Windows are saved when you leave Work for Personal or Mixed. Look for `displays restore:` lines in the
  log: `windows back: moved N` means they were moved.
- **Bring Mac windows back** in the menu (or `mac/g95nc.sh unpark`) plugs the inputs in and restores again.

## The right half is black after Work

Rarely, the direct cable's pane stays black although every reading is right and macOS sees the display.
Work ends with a BetterDisplay reinitialize of that connection, which fixes it. If it happens anyway, use
BetterDisplay's "Reinitialize" (or bind a hotkey to "reinitialize all displays").

## The dock half comes back at a low resolution

A dock (seen with a Dell WD19TB) sometimes hands macOS no EDID for its input, so macOS falls back to a
generic 1024x768 mode and BetterDisplay lists the display as "Non-PnP". The switcher notices, notifies
you and saves a snapshot to `~/Library/Logs/g95nc-diag/` (take one by hand with `mac/g95nc.sh diag`).
Reinitializing the display or replugging the dock usually fixes it, sometimes only after a try or two.
Don't disconnect a "Non-PnP" input in BetterDisplay: it may only come back with a physical replug.

## "Couldn't plug the Mac's monitor inputs back in"

BetterDisplay couldn't reconnect an input that was parked. Seen when the Mac's screens were asleep. The
script keeps the input in its park record, so clicking again retries. If it keeps failing, use
BetterDisplay → Connect all displays, or unplug and replug the cable or dock.

## "Only 1 of 2 monitor inputs came back"

An input didn't reconnect after being parked (seen when the dock's input had turned "Non-PnP"). Unplug
and replug the dock, then switch again.

## Don't write 0xF1, 0xE7 or 0xE1

Writing them (for example with `mac/g95nc.sh set`) turned the split into a blue/black top-and-bottom
arrangement that no DDC read shows. Only turning the monitor off and on fixed it.

## Cables and ports

| Connection | DDC/CI (commands) | Notes |
|---|---|---|
| Mac → USB-C/Thunderbolt to HDMI → monitor | works | carries all commands |
| Mac → dock → HDMI | usually blocked | fine as a second picture source; a dock's HDMI 2.0 port limits that half to 4K60 with 4:2:2 colour, so the halves can look slightly different and tear at the seam when scrolling |
| PC → DisplayPort 2.1 | no reply from the PC | the PC doesn't send commands; the Mac does |
| PC → DisplayPort 1.4 | works from the PC | caps the PC at 120 Hz |

If you set the monitor's DisplayPort mode to 1.4 to experiment from the PC, set it back to 2.1 for the
full refresh rate.

## I moved the folder

Run `mac/install.sh` again. The SwiftBar plugin finds `g95nc.sh` through its link, and G9 Toggle.app
stores the full path.
