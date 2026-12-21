# Auto-Shutdown Daemon & KernelSU Module (`asds`)

A lightweight, battery-saving **KernelSU / APatch / Magisk module** and CLI controller for rooted Android devices that automatically powers off the device after prolonged inactivity, featuring deep-sleep awareness, dynamic status-bar notifications, touch-to-snooze warnings, a KernelSU WebUI dashboard, and an Action-button toggle.

Tested and validated on **Android 14 through Android 17 (LineageOS 24)**.

---

## Key Features

* **Complete KernelSU / BakaSU Module (No Metamodule Required):** Includes `module.prop`, `customize.sh`, `service.sh`, `action.sh`, `uninstall.sh`, and an offline **WebUI** (`webroot/`). Because `customize.sh` installs the `asds` CLI directly into `/data/adb/ksu/bin/asds` (or `/data/adb/ap/bin/asds` on APatch) without shipping a `system/` overlay directory, BakaSU and KernelSU will **not** prompt you to install a metamodule. (On Magisk, `customize.sh` generates `system/bin/asds` during install.)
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
| `KEEP_AWAKE` | `1` | `1` holds a partial wakelock while screen is off so deep sleep does not stall the countdown (`asds_warning` is always held during the 60s warning). |

---

## How It Works & When the Timer Starts

1. **At Boot (`service.sh`):** Once Android finishes booting (`sys.boot_completed=1`), the daemon launches immediately and sets an initial deadline (`now + INACTIVITY_TIMEOUT`).
2. **Notification Readiness:** On Android 13–17 with File-Based Encryption, `NotificationManagerService` and User 0 CE storage (`sys.user.0.ce_available`) may still be locked right after reboot. The timer runs immediately, while the daemon retries notification permissions and posts the startup notification as soon as Android unlocks/is ready (every 10s for up to 60s, then on regular polls).
3. **While Screen Is ON (or Charging with `SKIP_IF_CHARGING=1`):** The timer stays **reset** (`0` inactive, full `2.5h` remaining).
4. **When Screen Turns OFF:** The countdown actively ticks down across kernel deep sleep using `/proc/uptime`. If user activity occurs between two polling checks, the timer resets back to `2.5h`.
5. **At Deadline (`2.5h` idle):** The daemon wakes the screen, waits 2 seconds, and runs a 60-second warning countdown. Any screen touch or button press snoozes for 20 minutes; zero interaction powers off the device cleanly.

```text
[Boot Complete]
       │
       ▼
[service.sh -> asds Daemon Starts] ──► Timer initialized; retries startup notif until SystemUI/CE ready
       │
       ├──► Screen ON (or Charging if SKIP_IF_CHARGING=1): Reset Deadline (0m inactive)
       │
       └──► Screen OFF: Count down until Deadline (resets if user activity seen between polls)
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
