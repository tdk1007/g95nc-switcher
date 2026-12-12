# Automatic switching (optional, off by default)

**In short:** you can tell the app to switch on its own when something happens. For example: the PC
wakes up, so show the PC; the Mac wakes up, so show the Mac. Before it switches, it counts down for a few
seconds so you can cancel. It won't switch while you're typing on the Mac or in a call, or right after you
switched by hand. Every time it decides *not* to switch, the log says why.

Status: the rules and safety checks are built and tested against the simulated monitor, along with Mac
wake/launch, PC network presence, `g9 event` and `g95nc://event/...` links. **Nothing here has run against a
real monitor yet**, so watch the first few switches.

## How it fits together

```
trigger (a name) ──► rules (config) ──► guards ──► countdown with Cancel ──► the normal switch
mac.wake, pc.wake,    which action,      debounce, cooldown,                   (same lock, same checks,
pc.online, ...        when, from where   in use, in a call                      same log)
```

Triggers are plain names, so anything can send one:

| Trigger | Sent by |
|---|---|
| `mac.launch` | the app, 5 s after it starts. At login, that's the Mac booting. |
| `mac.wake` | the app, when the Mac wakes from sleep |
| `mac.screens.wake` | the app, when the screens wake without a system sleep |
| `pc.online` / `pc.offline` | the presence watcher: the PC starts or stops answering ping. The PC needs no software. |
| `pc.boot` / `pc.wake` | the PC itself, Home Assistant, or a Shortcut, with `g9 event pc-wake` or the link `g95nc://event/pc-wake` (links have to be turned on in Settings > Advanced) |
| anything else | `g9 event <name>`. Dashes and dots are the same: `pc-wake` = `pc.wake`. |

## Config

In `~/.config/g95nc/config.json` (full example: [../examples/config.json](../examples/config.json)):

```json
"auto": {
  "enabled": true,
  "countdown": 5,
  "manualCooldown": 10,
  "debounce": 60,
  "macInUseSeconds": 60,
  "skipDuringCalls": true,
  "rules": [
    { "trigger": "mac.wake", "action": "switch work", "onlyFrom": ["personal"], "between": ["07:00", "19:00"], "weekdays": [1,2,3,4,5] },
    { "trigger": "pc.wake",  "action": "switch personal", "between": ["17:00", "02:00"] },
    { "trigger": "pc.online", "action": "switch personal", "enabled": false }
  ],
  "presence": [ { "name": "pc", "host": "my-pc.local", "interval": 10 } ]
}
```

- **`enabled`**: the master switch. Without `"enabled": true` nothing switches automatically, whatever
  the rules say.
- **A rule:** `trigger` plus `action`. The action is `switch <mode or scene>`, `toggle`, `unpark`, or just a
  mode or scene name. Rules can also have:
  - `between`: a local time window; it can wrap midnight
  - `weekdays`: 1 = Monday … 7 = Sunday
  - `onlyFrom`: run only when the monitor shows one of these modes
  - `countdown`: overrides the global countdown; 0 = none
  - `enabled: false`: keep the rule but don't use it
  - `force`: skip the in-use, in-call and cooldown checks
  The first matching rule for a trigger wins. If its conditions fail, the next rule for the same trigger
  gets a turn.
- **Guards**, for every rule unless it has `force`:
  - **debounce:** the same trigger fires once per `debounce` seconds
  - **manual cooldown:** nothing automatic for `manualCooldown` minutes after a switch by hand (menu,
    CLI, URL, Shortcuts)
  - **Mac in use:** the app won't switch *away* from the Mac if the keyboard or mouse was used in the last
    `macInUseSeconds` seconds. Switching *to* the Mac isn't affected.
  - **In a call:** the app won't switch away from the Mac while a microphone or camera is in use
    (`skipDuringCalls`)
  - **Already there**, **a switch already running**, and the shared lock with `g95nc.sh`
- **Presence:** each watcher pings `host` every `interval` seconds. After `upAfter` answers in a row
  (default 2) it sends `<name>.online`; after `downAfter` misses (default 3), `<name>.offline`. The state
  it finds when the app starts doesn't count, so launching the app while the PC is on doesn't trigger
  `pc.online`.

**Check without switching:**

```bash
g9 event pc-wake --dry-run
```

It prints the decision and the reason. `g9 sensors` shows the idle time and call detection the guards see.

## The countdown

- **In the app:** a notification, a number of seconds next to the menu bar icon, and **Cancel automatic
  switch to …** at the top of the menu.
- **From `g9 event`:** the seconds count down in the terminal; Ctrl-C cancels.

## From the PC

The PC can't switch the monitor itself: DDC over DisplayPort 2.1 gets no answer from it. So the PC tells
the Mac, and the Mac switches. There are three ways, from least to most setup. None has been tried end to end yet.

### 1. Nothing on the PC: presence

Add a `presence` watcher with the PC's address: its LAN IP, `name.local`, or its Tailscale name. Then use
a `pc.online` rule. It sees the PC about 20 s after it boots or wakes, as soon as it answers ping. Windows
blocks ping by default; allow "File and Printer Sharing (Echo Request - ICMPv4-In)" in Windows Defender
Firewall for your private network.

### 2. Home Assistant

If Home Assistant already knows when the PC is on (a ping sensor, HASS.Agent, the PC's smart plug), an
automation can send `pc.wake`. Use a `shell_command` that runs `g9 event pc-wake` over SSH on the Mac
(option 3).

### 3. The PC says so: Task Scheduler

SSH to the Mac and run `g9`. This needs Remote Login on the Mac (System Settings
→ General → Sharing) and an SSH key on the PC. Tailscale SSH also works.

```powershell
ssh you@your-mac.local "'/Applications/G95NC Switcher.app/Contents/MacOS/g9' event pc-wake"
```

That runs the decision in `g9` itself: the rules, guards and lock all apply, but the countdown shows in
the SSH session, not on the Mac.

**Task Scheduler steps** (Windows 11):

1. Open Task Scheduler → **Create Task…** (not "Basic Task").
2. **General:** name it "G95NC: PC woke". Choose "Run only when user is logged on" (your SSH key is in
   your user profile), and tick "Hidden".
3. **Triggers → New…:**
   - for wake: **On an event**, Log **System**, Source **Power-Troubleshooter**, Event ID **1**
   - for boot: a second task "G95NC: PC booted" with **At log on** (or **At startup**, with the task
     running whether or not you're logged on). Under Advanced settings, **Delay task for 30 seconds** so
     the network is up. Use `pc-boot` in its command.
4. **Actions → New…:** Program `ssh`. Arguments: everything after `ssh` in the command above.
5. **Conditions:** untick "Start the task only if the computer is on AC power"; tick "Start only if the
   following network connection is available: Any connection".
6. **Settings:** "If the task is already running: Do not start a new instance".

Test it with right-click → **Run**, then check the Mac's log
(`~/Library/Logs/g95nc-app.log`, lines starting with `auto:`).

## Known limits

- **A sleeping Mac can't act.** If the Mac is asleep when the PC wakes, nothing switches until the Mac
  wakes. A `mac.wake` rule can catch up then. One way around it, untested: the
  monitor's own source detection. The G95NC's menu may have "Source Detection: Auto", which jumps to an input
  that comes alive. It probably doesn't apply in split screen (PBP).
- Call detection covers the microphone and camera through Core Audio and CoreMediaIO ("in use by any
  app"). Calls with both muted at the device level may not count.
- Wake triggers need the app running (it starts at login); `g9` alone has no wake watcher.
