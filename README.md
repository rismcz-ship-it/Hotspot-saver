# Hotspot-saver

Pause Windows updates automatically while you are on a phone hotspot. Restore everything when you connect to a normal network.

Zero dependencies: Windows PowerShell 5.1, Windows Firewall and Task Scheduler only. Windows 10 and 11.

## What it does

Hotspot-saver runs a small hidden watcher. Every 5 seconds it checks the current Wi-Fi name (SSID).

| On a listed hotspot | On any other network |
|---|---|
| Adds outbound firewall block rules for Windows Update (`wuauserv`, `DoSvc`, `UsoSvc`) | Removes the firewall rules |
| Pauses Windows Update for 35 days and renews the pause while you stay connected | Restores the pause settings you had before |
| Sets the Microsoft Store policy `AutoDownload = 2` (no automatic app updates) | Restores the previous Store setting |
| Optionally blocks extra programs from `blockedPrograms` | Removes those rules too |

It only restores settings that it changed itself. If you change the pause or Store setting by hand while protected, Hotspot-saver leaves your change alone.

## Quick start

Run these in PowerShell:

```powershell
git clone https://github.com/rismcz-ship-it/Hotspot-saver.git
cd Hotspot-saver

# 1. Add your hotspot name (the exact Wi-Fi SSID)
powershell -NoProfile -ExecutionPolicy Bypass -File src\HotspotSaver.ps1 add "Richard's S24"

# 2. Install the background watcher (asks for administrator rights)
powershell -NoProfile -ExecutionPolicy Bypass -File src\HotspotSaver.ps1 install
```

`install` registers a scheduled task named `HotspotSaver`. It runs at startup as SYSTEM and starts the watcher. If you are already on a listed hotspot, protection starts immediately.

The repo folder must stay where it is. If you move it, run `install` again.

## Commands

All commands use the same entry script: `powershell -NoProfile -ExecutionPolicy Bypass -File src\HotspotSaver.ps1 <command>`.

| Command | What it does | Needs admin |
|---|---|---|
| `install` | Creates the scheduled task and starts protection | Yes (asks automatically) |
| `uninstall` | Stops the task, removes it and restores all settings | Yes (asks automatically) |
| `status` | Shows Wi-Fi, hotspot match, protection state, watcher heartbeat, firewall rule count, pause expiry and Store setting | No |
| `add <ssid>` | Adds a hotspot name to `config.json` | No |
| `remove <ssid>` | Removes a hotspot name from `config.json` | No |
| `list` | Lists hotspot names | No |
| `sync` | Runs one check now | Yes |
| `watch` | Runs the watcher loop in this window (the task runs this) | Yes |

The watcher reads `config.json` on every loop. After `add` or `remove`, the change takes effect in about 5 seconds. No reinstall is needed.

## Config file

`config.json` lives in the repo root. `install` creates it from `config.example.json` the first time. It is ignored by git, so your hotspot names are not published.

```json
{
  "hotspots": ["Richard's S24"],
  "pollSeconds": 5,
  "pauseWindowsUpdate": true,
  "blockStoreAutoUpdates": true,
  "blockedServices": ["wuauserv", "DoSvc", "UsoSvc"],
  "blockedPrograms": []
}
```

| Field | Default | Meaning |
|---|---|---|
| `hotspots` | `[]` | Wi-Fi SSID names that turn protection on. Exact match, case does not matter. |
| `pollSeconds` | `5` | How often the watcher checks the Wi-Fi. |
| `pauseWindowsUpdate` | `true` | Pause Windows Update for 35 days while on a hotspot. |
| `blockStoreAutoUpdates` | `true` | Set `HKLM\SOFTWARE\Policies\Microsoft\WindowsStore\AutoDownload = 2`. |
| `blockedServices` | `wuauserv`, `DoSvc`, `UsoSvc` | Windows service names blocked outbound by firewall rules while on a hotspot. |
| `blockedPrograms` | `[]` | Full exe paths blocked outbound while on a hotspot, for example `C:\Program Files\App\updater.exe`. |

## What it does NOT cover

- **Windows Home and the Store policy:** Some Windows 11 Home builds ignore the `AutoDownload` policy. Hotspot-saver still sets it and restores it. Check the Store app settings if in doubt.
- **Apps with their own updater:** ChatGPT/Codex runtime updates, Zen, NVIDIA, ASUS Armoury Crate, Steam and other apps update outside Windows Update. Windows cannot separate an app's update traffic from its normal traffic. To block a vendor updater, add its service to `blockedServices` or its exe to `blockedPrograms`, or do not keep the app open on the hotspot.
- **No tool can stop every update with 100% certainty.** Windows Update can retry, and a new Windows build can change how updates work. The firewall block adds a hard stop while you are on the hotspot.
- **Do not stay on a hotspot for weeks.** Connect to normal Wi-Fi now and then so security updates can install.

## Files, state and logs

| Path | Purpose |
|---|---|
| `config.json` | Your hotspot list and settings |
| `%ProgramData%\HotspotSaver\state.json` | Saved previous settings, used to restore them |
| `%ProgramData%\HotspotSaver\hotspot-saver.log` | Time-stamped log of what the watcher did |
| `%ProgramData%\HotspotSaver\heartbeat.txt` | Last watcher check (pid and UTC time), shown by `status` |
| Scheduled task `HotspotSaver` | Runs `watch` at startup as SYSTEM |
| Firewall group `HotspotSaver` | Outbound block rules. They exist only while protection is on. |

`status` shows all of this at a glance.

## How restore works

Before it changes anything, Hotspot-saver saves the old values in `state.json`. When you leave the hotspot:

1. Firewall rules in group `HotspotSaver` are removed.
2. The Windows Update pause values are put back, but only if they still equal what Hotspot-saver wrote.
3. The Store `AutoDownload` value is put back (or removed if it did not exist), with the same check.

If a step fails, the state stays active and the watcher retries on the next loop.

## Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Run-Tests.ps1
```

The tests need no administrator rights. They cover netsh parsing, hotspot matching, config handling, pause timestamps, registry snapshot/restore, and the full sync lifecycle with mocked Wi-Fi and firewall.

## Credits

Inspired by other open-source hotspot tools, in particular [hotspot-data-saver](https://github.com/knowprasad/hotspot-data-saver) and [hotspot-mode](https://github.com/gencmedya/hotspot-mode) (both MIT). Hotspot-saver is a separate, smaller implementation: PowerShell only, no tray app, no always-on Python process.

## License

MIT. See [LICENSE](LICENSE).
