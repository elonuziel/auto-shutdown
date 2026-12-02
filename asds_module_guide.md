# Auto-Shutdown Daemon & Controller (ASDS) — KernelSU Module Guide

A complete guide for building, installing, customizing, and verifying the **ASDS KernelSU / APatch / Magisk module** on **Android 10 through Android 17 (LineageOS 24)**.

---

## Table of Contents
1. [Module Architecture](#1-module-architecture)
2. [Building the Flashable Module ZIP](#2-building-the-flashable-module-zip)
3. [Flashing in KernelSU / BakaSU / APatch / Magisk](#3-flashing-in-kernelsu--bakasu--apatch--magisk)
4. [Fast Direct Install (No ZIP Required)](#4-fast-direct-install-no-zip-required)
5. [Using WebUI, Action Button, & CLI](#5-using-webui-action-button--cli)
6. [Troubleshooting & Verification](#6-troubleshooting--verification)

---

## 1. Module Architecture

All module files live directly in this repository:

```text
auto-shutdown/
├── module.prop          # Module metadata (id, name, version, versionCode)
├── customize.sh         # Install-time setup (permissions, config init, legacy cleanup)
├── service.sh           # Boot hook (waits for sys.boot_completed=1, starts daemon)
├── action.sh            # Manager Action button (toggles daemon start/stop)
├── uninstall.sh         # Removal cleanup (stops daemon, removes runtime/config files)
├── auto_shutdown.sh     # Core daemon engine + config manager + CLI menu
├── system/
│   └── bin/
│       └── asds         # Systemless CLI wrapper placed into /system/bin
└── webroot/             # Offline KernelSU Manager WebUI
    ├── index.html
    ├── style.css
    └── app.js
```

### Key KernelSU Compatibility Details

* **No Metamodule Required for CLI:** KernelSU v2+ uses metamodules (like `meta-overlayfs`) to mount `system/bin/asds`. To guarantee `asds` works even when no metamodule is installed, `customize.sh` also places a wrapper script at `/data/adb/ksu/bin/asds` (and `/data/adb/ap/bin/asds` on APatch).
* **WebUI Permissions:** `customize.sh` sets permissions only on the module scripts and `system/`, leaving `webroot/` untouched so KernelSU assigns the WebView SELinux labels cleanly.
* **Upgrade-Safe Settings:** User configuration is stored at `/data/adb/auto_shutdown/config.sh` outside `/data/adb/modules/auto_shutdown`, so flashing updates preserves all timeouts and notification preferences.

---

## 2. Building the Flashable Module ZIP

From the repository root on Windows, macOS, or Linux:

```sh
python build.py
```

Or on Linux / Android (Termux) / Git Bash:

```sh
sh build.sh
```

This creates `asds-module.zip` containing only the clean module payload with LF line endings and Unix executable permissions (`0755`) already set.

---

## 3. Flashing in KernelSU / BakaSU / APatch / Magisk

1. Copy `asds-module.zip` to your device's `Download` folder (e.g., `adb push asds-module.zip /sdcard/Download/`).
2. Open **KernelSU Manager** (or BakaSU / APatch / Magisk).
3. Go to **Modules** $\rightarrow$ **Install from storage**.
4. Select `asds-module.zip`.
5. Reboot once installation finishes.

---

## 4. Fast Direct Install (No ZIP Required)

You can push this repository to `/sdcard/Download/auto-shutdown` and install directly into `/data/adb/modules/auto_shutdown` from a root shell:

```sh
su
cd /sdcard/Download/auto-shutdown
sh installer.sh
```

`installer.sh` copies all module files (including `webroot/`, `action.sh`, `uninstall.sh`, `service.sh`, and `system/bin/asds`), sets permissions, initializes `/data/adb/auto_shutdown/config.sh` if missing, cleans up any old `/data/adb/service.d/auto_shutdown.sh` copy, creates `/data/adb/ksu/bin/asds`, and restarts the daemon immediately.

---

## 5. Using WebUI, Action Button, & CLI

* **KernelSU WebUI:** Tap **Open / WebUI** on the **Auto-Shutdown Daemon (ASDS)** card in KernelSU Manager to monitor live countdown, snooze, toggle the daemon, edit all configuration timers, or inspect logs.
* **KernelSU Action Button:** Tap **Action** on the module card to immediately toggle the daemon between running and stopped.
* **CLI (`asds`):** Run `su` then `asds` for the interactive menu, or use direct commands:
  * `asds status` / `asds status --json`
  * `asds snooze`
  * `asds start` / `asds stop` / `asds restart` / `asds toggle`
  * `asds config` / `asds set INACTIVITY_TIMEOUT 7200`
  * `asds log 30` / `asds clear-log`

---

## 6. Troubleshooting & Verification

### Verify Daemon is Running
```sh
su -c "asds status"
```

### View Live Execution Log
```sh
su -c "asds log 30"
```

### Quick Safe Test (2-Minute Timeout Without Modifying Long-Term Preferences)
You can temporarily inspect how `dumpsys power` reports activity on your ROM:
```sh
su -c "dumpsys power | grep -iE 'mWakefulness|lastUserActivityTime|Display Power'"
```

### Manual 10-Second Unattended Shutdown Dry-Run
Run this in a root terminal (with ADB disconnected or without touching the screen) to confirm wake + touch baseline detection on your device:

```sh
su -c 'sh -c "
input keyevent 26
sleep 3
input keyevent 224
sleep 2
BASE_ACT=\$(dumpsys power 2>/dev/null | sed -n \"s/.*[lL]astUserActivityTime[=:][ ]*\([0-9][0-9]*\).*/\1/p\" | head -n1)
echo Baseline activity: \$BASE_ACT
echo Countdown started. Do not touch the screen...
COUNT=10
while [ \$COUNT -gt 0 ]; do
    echo Shutting down in \$COUNT...
    sleep 2
    COUNT=\$((COUNT - 2))
    CURR_ACT=\$(dumpsys power 2>/dev/null | sed -n \"s/.*[lL]astUserActivityTime[=:][ ]*\([0-9][0-9]*\).*/\1/p\" | head -n1)
    if [ -n \"\$BASE_ACT\" ] && [ -n \"\$CURR_ACT\" ] && [ \"\$CURR_ACT\" != \"\$BASE_ACT\" ]; then
        echo Touch detected! Test aborted safely.
        exit 0
    fi
done
echo Triggering shutdown...
svc power shutdown
"'
```
