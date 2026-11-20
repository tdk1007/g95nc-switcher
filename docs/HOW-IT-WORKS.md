# How it works

## The short version

Monitors understand a small set of remote-control commands sent over the video cable, called
**DDC/CI**. Each command is a code (a "VCP code") plus a value: "set input to DisplayPort",
"turn split screen on". `g95nc.sh` sends those codes with `betterdisplaycli`, reads the result back,
and tries once more if the monitor didn't take it.

## VCP codes used

All values below were checked on one G95NC from a Mac over a direct HDMI cable.

### `0x60`: input source (full screen)

| Write | Input |
|---|---|
| `0x05` | HDMI 1 |
| `0x06` | HDMI 2 |
| `0x0F` | DisplayPort |
| `0x12` | ignored on 1008.2, though community docs list it as HDMI 2 |

Reads on firmware 1009.2 return different codes for the same inputs: `0x11` HDMI 1, `0x12` HDMI 2,
`0x0F` DisplayPort (1008.2 read back `0x05`/`0x06`). The script treats both codes as the same input.
In split screen, `0x60` reads the **left** pane's source. The code for full-screen HDMI 3 isn't known.

### `0xE2`: layout (split screen on/off) — firmware 1009.2+

| Write | Effect |
|---|---|
| `0x00` | split off (full screen) |
| `0x01` | turn on the **last-used** layout (side-by-side, or PIP if that was used last) |
| `0x03` | 2-way 50/50 — ignored when coming from full screen |
| `0x06`–`0x09` | 3-way layouts — `0x07` ignored when coming from full screen |
| `0x10` | picture-in-picture (PIP) |

So from full screen, `0x01` is the only way into side-by-side.

Reads return a status:

| Read | Meaning |
|---|---|
| `0x3900` | full screen (last split layout was side-by-side) |
| `0x390E` | full screen (last split layout was PIP) |
| `0x3901` | 2-way side-by-side (PBP) |
| `0x390F` | PIP |

### `0xE3`: which source goes in which pane — firmware 1009.2+

Write `(pane << 8) | source`, where pane `0` = left, `1` = right, and source `0x00` HDMI 1,
`0x01` HDMI 2, `0x02` HDMI 3, `0x10` DisplayPort. Examples: `0x0000` = HDMI 1 on the left,
`0x0101` = HDMI 2 on the right, `0x0010` = DisplayPort on the left.

Reads return `(left source << 8) | right source`, e.g. `0x0001` = HDMI 1 left, HDMI 2 right. The script
uses this to confirm the panes the same way it confirms the input in full screen.

## What each mode does

- **Work (split):** if not split, `E2=0x01`. Then `E3` for each pane that isn't on its source yet.
  Read `E3` back and compare.
- **Work (single) / Personal:** if split, `E2=0x00`. Then `0x60=<input>`, polling until the monitor
  reports it.
- **Mixed:** like Work (split), with the Mixed panes.
- **Toggle:** if the PC is full screen → Work, otherwise → Personal.

Details that shaped the script:

- **Moving a source to the other pane:** the monitor may refuse to put a source in one pane while it's
  still showing in the other. Going from Mixed (PC | HDMI 1) to Work (HDMI 1 | HDMI 2), the script sets the
  right pane first, then the left.
- **Turning split on** keeps the left pane on the current full-screen input and puts the right pane on its
  last source. From the PC that gives DisplayPort | HDMI 2, so Work then needs one `E3` write.
- **Every layout change makes macOS drop and re-add the monitor** (about 10 s), and BetterDisplay gives it
  new **tagIDs** (its ID for each connection). The script waits for the list of tagIDs to change, then finds
  the connection that answers DDC again. The monitor appears once per cable, and only the direct cable
  answers, so the script tries each one.
- **Stale reads:** BetterDisplay sometimes returns the previous reply instead of failing, even seconds
  later (a brightness read of 10 followed by a layout read of "10"). Each code has its own range
  (`E2` must be `0x39xx`, `E3` bytes must be source codes, `0x60` a known input), and a reply that repeats
  a different code's last answer is retried.
- **Inputs not on screen** can vanish from macOS's display list, so the script trusts the monitor's reads,
  not macOS. The direct cable still takes commands while the PC is full screen.

## Firmware

The split-screen codes come from [mwd102/g95nc-ddc](https://github.com/mwd102/g95nc-ddc).
[Its issue #1](https://github.com/mwd102/g95nc-ddc/issues/1) compared two firmware versions on one monitor,
and this project saw the same:

| Firmware | `0x60` input | `0xE2` / `0xE3` split screen |
|---|---|---|
| 1008.2 | works (reads `0x05`/`0x06`/`0x0F`) | rejected as unsupported; writes ignored |
| 1009.2 | works (reads `0x11`/`0x12`/`0x0F`) | works |

In October 2026, 1008.2 was still the newest firmware on Samsung's regional support pages for
LS57CG952NNXZA (other regions may differ); 1009.2 was on Samsung's download server but not linked from those
pages. Ask Samsung support or check your region's page for the model. The file this project was tested with:

- `M-C9557GGPA-1009.2.zip`, SHA-256
  `d00f00532e144d2458e21e6ff2f9436d918a3a2d4257421c45764a7091604566`
- inside: `M-C9557GGPA-1009.2[F887].img` (9,733,056 bytes). Keep `[F887]` in the name: the monitor looks
  for `M-C9557GGPA-****.*`, and `F887` is the file's checksum.

Flashing is at your own risk; follow
[Samsung's USB update guide](https://www.samsung.com/ca/support/displays/update-your-samsung-gaming-monitor-using-a-usb-device/).
If the monitor says "No update files found", the USB stick is usually the problem:

1. Format it FAT32 with an MBR partition map (not GUID):
   `diskutil eraseDisk FAT32 G95NC MBRFormat /dev/diskN` (check the disk number with `diskutil list`!).
2. Copy without macOS metadata: `cp -X 'M-C9557GGPA-1009.2[F887].img' /Volumes/G95NC/`, then
   `dot_clean /Volumes/G95NC` so there's no hidden `._` file next to it.
3. Plug it into the port labeled **SERVICE**.

After updating, you may need to unplug and replug the direct HDMI cable before macOS sees it again.

## Why PIP was dropped

- Once PIP has been the last split layout, `E2=0x01` brings PIP back instead of side-by-side.
- From PIP, only `E2=0x00` (off) works; `0x03` is ignored. No DDC path from PIP to side-by-side was found.
- Right after entering PIP, DDC on the Mac's cable can stop answering for a minute or more.

So the script never uses PIP. If the monitor remembers PIP (for example after someone used it with the
joystick), Work turns the split off again and tells you to turn on side-by-side once with the joystick
(PIP/PBP menu → PBP, 2 screens). After that, `0x01` brings side-by-side back.

## Parking and putting windows back

- **Parking:** Personal unplugs both of the Mac's monitor inputs in software (BetterDisplay
  `--connected=off`), Mixed unplugs the direct cable (it isn't on screen there). macOS then moves windows
  and the cursor to the laptop. Every switch plugs them back in first, because DDC can't reach an
  unplugged input. `G95NC_PARK=mirror` makes them mirror the laptop screen instead (public macOS API).
- **Why the script moves windows itself:** each input gets a new display identity when the layout changes
  (split vs full screen), so macOS doesn't recognize the returning screen and leaves windows on the laptop.
  Before leaving Work, the helper (`mac/displays/g95nc-displays.swift`) saves the screen arrangement and
  every window on the monitor (Accessibility API).
- **Restoring:** Work starts the helper in the background right after plugging the inputs back in. The
  moment the saved screens are back (matched by identity, or by size when one comes back under another
  identity) it restores the arrangement and the windows, while the script is still talking to the
  monitor. It then watches for a few seconds and undoes any window macOS moves while the monitor settles.
- **Waiting on macOS, not on tags:** after a layout change the script waits until macOS has dropped and
  re-added the monitor and things have been still for a second, then looks for the connection that
  answers DDC. Which inputs get re-added, and whether BetterDisplay hands out new tagIDs, varies.
- **Late screens:** parking the direct cable can make the dock's input reappear (sometimes as a nameless
  "Non-PnP" screen). Personal looks once more after parking and parks any G95NC input that showed up.
- **Checks after Work:** the script reinitializes the direct cable's connection (a pane sometimes stayed
  black), checks that both inputs are back, and checks the dock's screen got a proper EDID; see
  [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

## Other notes

- **Stale reads:** `betterdisplaycli` sometimes returns the previous reply, even seconds later. Every read
  is range-checked against what that code can return and retried.
- The monitor ignores a pane write that comes less than about **4 s** after the previous one.

- **Capabilities string** reported by the monitor (over DisplayPort 1.4 from Windows):
  `(prot(monitor)type(lcd)model(FALCON)cmds(01 02 03 07 0C E3 F3)vcp(02 04 05 08 10 12 14(05 08 0B 0C) 16 18 1A 52 60(01 03 04 11 12 0F 10) 62 8D FF)mswhql(1)mccs_ver(2.0)asset_eep(32)mpu_ver(01))`.
  It doesn't list `E2`/`E3`, but they work on 1009.2.
- `0x10` (brightness) reads and writes through both BetterDisplay methods, `ddc` and `ddcAlt`.
- `0xE8` (audio source in split screen) is decoded by mwd102/g95nc-ddc but not used here.
