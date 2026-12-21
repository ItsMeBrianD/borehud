# borehud

CC: Tweaked scripts for a heads-up display of a bore (a Create / Sable ship):

- `borehud/bore_tx.lua` runs on the bore's onboard computer. It reads every peripheral
  the avionics controller bridges and broadcasts a metrics packet on channel 4242.
- `borehud/bore_hud.lua` runs on Advanced Peripherals Smart Glasses (Overlay module plus
  a wireless or ender modem) and draws the panel. The first page is a short summary:
  tracks on the ground, fuel, cargo, any warnings and the top suspension tip. Tap the
  hotkey to page through every peripheral, hold it to hide or show the HUD. Panel
  settings: `bore_hud set <key> <value>` (saved in `/borehud/config/hud.cfg`), for example
  `bore_hud set guiWidth 822` (bigger moves it right) or `bore_hud set summaryOnly true`.
- Suspension tuning: bore_tx watches every wheel mount (extension, lift-off, grip) and
  the roll and pitch while you drive, and turns that into plain suggestions (lifting while
  tilted, sitting on the compression stop, rocking, riding too heavy). The top tip shows
  on the HUD. For a test: `tune reset` (reboots), drive a loop for a minute or two, then
  Ctrl+T and `tune` for the full report.

- `borehud/router.lua` also runs on the bore's computer, next to bore_tx. It reads the
  control panel's Redstone Link signals through Propulsion: Simulated's `links` API and
  sets the two track speed controllers (W/S drive, A/D steer).
  Change its settings in `/borehud/config/router.cfg` (any key of its `CFG`), because
  updates replace `router.lua`. If it stops (a missing speed controller, say), the error
  shows under bore_tx's lines and in `/borehud/logs/router.log`, and bore_tx keeps
  running. Ctrl+T stops both and zeroes the tracks.

Both update themselves from this repo, so there is no more pasting from pastebin.

## Install
On each device (HTTP must be enabled on the server), run:
```
wget run https://raw.githubusercontent.com/ItsMeBrianD/borehud/main/install.lua
```
It picks the role from the device (Smart Glasses get `hud`, anything else gets `tx`).
To choose, add `tx` or `hud` at the end. It writes `/borehud`, `/startup.lua`,
`/borehud/ROLE`, `/borehud/COMMIT` and `/borehud/config/github.cfg`, then reboots.
An old `startup.lua` that isn't borehud's is moved to `startup.lua.old`.

## Updates
`startup.lua` runs the app with the updater next to it (`borehud/lib/github.lua`,
`borehud/lib/ghupdate.lua`, ported from FactoryOS):

- Every `checkMinutes` (15) it asks GitHub for the latest commit on `main`. A new commit
  is downloaded file by file, pinned to its sha, and every size is checked. Only files
  that changed are swapped in, with a backup, and then the computer reboots.
- If the new code crashes in its first minute, or the computer boots 3 times without
  getting there, the backup is put back and that commit is skipped from then on.
- If the app crashes at any other time, the updater keeps running and checks every 5
  minutes, so pushing a fix is enough.
- GitHub allows 60 API calls an hour per server IP without a login, shared with every
  other computer on the server. A 403 or 429 waits until the limit resets.

Commands (Ctrl+T first, to get to the shell):

| Command | What it does |
| --- | --- |
| `update` | Check now and install the latest commit, even one that was rolled back |
| `update status` | Installed commit, role and settings |
| `update rollback` | Undo the last update |
| `update log` | The end of `/borehud/logs/update.log` |
| `update auto on` / `off` | Install automatically, or only report |
| `tune` / `tune reset` | Suspension report / start a new test drive |
| `router scan` | Print link frequencies as you press panel keys |
| (panel) snap | With `inputs.snap = { item1, item2 }` in `router.cfg`: while the signal is high, the bore slowly turns to the nearest 90 deg (A/D override it; `snapTurn`, `snapDeadband` tune it) |
| `router assign` | Spin each speed controller in turn and say which is the left track, right track or borehead; saved to `router.cfg` |
| (panel) drill activation | Industrial belt + crushing wheel link: the borehead ramps up to `headRpm` (256) while it's on and stops when it's off |
| `router head on` / `off` | Only with the drill input turned off (`inputs = { head = false }`): spin the head up at start, or not |
| `bore_tx dump` | Write every peripheral and its methods to `bore_dump.txt` |

Settings are in `/borehud/config/github.cfg`: `enabled`, `owner`, `repo`, `branch`,
`autoApply`, `checkMinutes`. A computer with `/.git` only checks and never installs.

## Repo layout
Only `startup.lua` and `borehud/` go onto a device (minus `config/`, `logs/`, `ROLE`,
`COMMIT` and dotfiles). `install.lua`, `README.md` and `test/` stay here.

## Tests
```
lua test/updater_test.lua
```
Needs Lua 5.2 or later. It runs the updater against an in-memory disk and a fake GitHub.
