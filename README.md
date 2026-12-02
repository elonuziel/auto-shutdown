# Auto-Shutdown Daemon & KernelSU Module (`asds`)

A lightweight, battery-saving **KernelSU / APatch / Magisk module** and CLI controller for rooted Android devices that automatically powers off the device after prolonged inactivity, featuring deep-sleep awareness, dynamic status-bar notifications, touch-to-snooze warnings, a KernelSU WebUI dashboard, and an Action-button toggle.

Tested and validated on **Android 14 through Android 17 (LineageOS 24)**.

---

## Key Features

* **Complete KernelSU Module Out of the Box:** Includes `module.prop`, `customize.sh`, `service.sh`, `action.sh`, `uninstall.sh`, `system/bin/asds`, and an offline **WebUI** (`webroot/`). Works in KernelSU even without a mounting metamodule by installing the `asds` CLI wrapper into `/data/adb/ksu/bin`.
* **KernelSU WebUI & Action Toggle:**
  * Tap **Open / WebUI** in KernelSU Manager for live countdown status, one-tap Snooze, Start/Stop/Restart controls, persistent configuration editor, and live logs.
  * Tap **Action** in KernelSU Manager to quickly toggle the daemon on or off.
* **Deep Sleep Resilience:** Uses monotonic hardware uptime from `/proc/uptime` instead of battery-draining wakelocks, ensuring accurate timers across device suspend.
* **Smart Touch Discrimination:** Monitors both `mLastUserActivityTime` and Android 14+ `PowerGroup` `lastUserActivityTime` to distinguish programmatic screen wakeups from real human touches or hardware button presses.
* **Persistent Upgrade-Safe Config:** Settings live in `/data/adb/auto_shutdown/config.sh`, surviving module updates cleanly.
* **Interactive Snooze & Instant Signal Wakeup:**
  * Touch the screen or press a physical button during the 60-second warning countdown to snooze for 20 minutes.
  * `asds snooze` and `asds stop` wake the background sleep immediately via `SIGUSR1`/`SIGTERM` without waiting for the next polling interval.
* **Tiered Safe Shutdown:** Sequentially invokes `svc power shutdown`, `setprop sys.powerctl shutdown`, and `/system/bin/reboot -p` as fallback.

---

## System Requirements

* Android 10 – 17 (AOSP, LineageOS, PixelOS, or stock OEM ROMs)
* Root access via **KernelSU**, **KernelSU-Next**, **BakaSU**, **APatch**, or **Magisk**
* Terminal emulator (Termux, TermOnePlus, or ADB Shell) for CLI usage

---

## Installation

### Option 1: Flashable Module ZIP (Recommended for KernelSU)

1. Build `asds-module.zip` (or use the generated `asds-module.zip`):
   ```sh
   python build.py
   # or on Linux / macOS / Termux:
   sh build.sh
   ```
2. Transfer `asds-module.zip` to your device (e.g. `adb push asds-module.zip /sdcard/Download/`).
3. Open **KernelSU Manager** (or BakaSU / APatch / Magisk) -> **Modules** -> **Install from storage** -> select `asds-module.zip`.
4. Reboot your device.

### Option 2: Direct On-Device Install (No ZIP Required)

Push or clone this repository to your device and run `installer.sh` as root:

```sh
su
cd /sdcard/Download/auto-shutdown
sh installer.sh
```

By default, `installer.sh` installs the full module directly into `/data/adb/modules/auto_shutdown` (including WebUI, `service.sh`, `action.sh`, `uninstall.sh`, and `/data/adb/ksu/bin/asds`) and starts the daemon immediately. Pass `--service-d` to install only into `/data/adb/service.d` instead.

---

## Module Layout

```text
auto-shutdown/
├── module.prop          # Module metadata for KernelSU / APatch / Magisk
├── customize.sh         # Installer hook (permissions, persistent config, CLI fallback)
├── service.sh           # Late-start boot service
├── action.sh            # Manager Action button hook (toggle daemon)
├── uninstall.sh         # Clean module removal hook
├── auto_shutdown.sh     # Core daemon engine, config manager, & CLI menu
├── system/
│   └── bin/
│       └── asds         # Systemless CLI entrypoint
├── webroot/             # Offline KernelSU WebUI dashboard
│   ├── index.html
│   ├── style.css
│   └── app.js
├── installer.sh         # Direct on-device module installer
├── build.py             # Cross-platform flashable ZIP builder (Python 3)
└── build.sh             # Shell ZIP builder
```

---

## CLI Usage (`asds`)

Run `su` followed by `asds` in any terminal to launch the interactive menu, or run subcommands directly:

| Command | Action |
| :--- | :--- |
| `asds` / `asds menu` | Open the interactive control menu. |
| `asds status [--json]` | Show daemon status, screen/charging state, and remaining countdown. |
| `asds snooze` | Immediately extend the countdown by `SNOOZE_TIME` (default 20m). |
| `asds start` | Start the background daemon if not running. |
| `asds stop` | Stop the daemon cleanly. |
| `asds restart` | Restart the daemon worker. |
| `asds toggle` | Toggle the daemon between running and stopped. |
| `asds reload` | Signal the running daemon to reload configuration immediately. |
| `asds config` | Display active configuration values. |
| `asds set <KEY> <VALUE>` | Update persistent config in `/data/adb/auto_shutdown/config.sh` and reload. |
| `asds log [lines]` | View recent daemon logs (default: 20 lines). |
| `asds clear-log` | Truncate `/data/local/tmp/shutdown_log.txt`. |

---

## Configuration

Settings persist across module updates in `/data/adb/auto_shutdown/config.sh` and can also be edited via the **KernelSU WebUI**, `asds` menu option `7`, or `asds set <KEY> <VALUE>`:

| Variable | Default | Description |
| :--- | :--- | :--- |
| `INACTIVITY_TIMEOUT` | `9000` | Seconds with screen off before triggering warning (2.5 hours). |
| `WARN_TIME` | `60` | Warning countdown duration in seconds before shutdown. |
| `SNOOZE_TIME` | `1200` | Snooze duration in seconds (20 minutes). |
| `CHECK_INTERVAL` | `900` | Polling interval in seconds while idle (15 minutes). |
| `SKIP_IF_CHARGING` | `0` | `1` pauses the inactivity timer while charging. |
| `ENABLE_NOTIFICATIONS` | `1` | `1` enables Android status-bar notifications via UID 2000. |
| `PROGRESS_NOTIFICATIONS` | `1` | `1` posts periodic countdown updates on each poll tick. |

---

## How It Works

```text
[Boot Complete]
       │
       ▼
[service.sh -> asds Daemon Starts] ──► Reads /proc/uptime & /data/adb/auto_shutdown/config.sh
       │
       ├──► Screen ON (or Charging if SKIP_IF_CHARGING=1): Reset Deadline
       │
       └──► Screen OFF: Wait until Deadline (wakes instantly on snooze/stop/reload)
                 │
                 ▼
       [Inactivity Limit Reached]
                 │
                 ▼
       [Wake Screen (KEYCODE_WAKEUP 224)]
                 │
                 ├──► Wait 2s for wake transition to settle
                 ├──► Capture baseline user activity timestamp
                 └──► Start WARN_TIME countdown (60s)
                           │
       ┌───────────────────┴───────────────────┐
       ▼                                       ▼
[Touch / Button / Snooze]               [Zero Interaction]
       │                                       │
       ▼                                       ▼
Snooze 20 Minutes & Reset              Tiered Shutdown (`svc power shutdown`)
```

---

## License

MIT License. See [LICENSE](LICENSE).
