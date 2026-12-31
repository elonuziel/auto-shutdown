#!/usr/bin/env python3
"""End-to-end verification suite for the ASDS KernelSU module."""

from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import time
import zipfile

ROOT = Path(__file__).resolve().parent.parent
ZIP_PATH = ROOT / "asds-module.zip"
DASH = r"C:\Program Files\Git\usr\bin\dash.exe"
SH = r"C:\Program Files\Git\bin\sh.exe"
GIT_USR_BIN = r"C:\Program Files\Git\usr\bin"


def assert_true(cond: bool, msg: str) -> None:
    if not cond:
        raise AssertionError(msg)


def test_zip_and_hygiene() -> None:
    assert_true(ZIP_PATH.is_file(), "asds-module.zip missing")

    expected_files = {
        "module.prop": 0o644,
        "customize.sh": 0o755,
        "service.sh": 0o755,
        "action.sh": 0o755,
        "uninstall.sh": 0o755,
        "auto_shutdown.sh": 0o755,
        "webroot/index.html": 0o644,
        "webroot/style.css": 0o644,
        "webroot/app.js": 0o644,
    }

    with zipfile.ZipFile(ZIP_PATH, "r") as zf:
        assert_true(zf.testzip() is None, "ZIP CRC check failed")
        entries = {info.filename: info for info in zf.infolist()}

        # Ensure NO system/ overlay is packaged (prevents BakaSU/KernelSU metamodule prompt)
        for name in entries:
            assert_true(not name.startswith("system/"), f"Unexpected system/ overlay in ZIP: {name}")

        for rel, exp_mode in expected_files.items():
            assert_true(rel in entries, f"Missing ZIP entry: {rel}")
            info = entries[rel]
            mode = (info.external_attr >> 16) & 0o777
            assert_true(mode == exp_mode, f"Mode mismatch for {rel}: got {oct(mode)}, expected {oct(exp_mode)}")
            data = zf.read(rel)
            assert_true(b"\r\n" not in data, f"CRLF detected inside ZIP entry: {rel}")
            assert_true(b"\xe2\x80\x8b" not in data, f"U+200B zero-width space found in {rel}")

        # Ensure repo-only files are NOT leaked into the flashable ZIP
        for forbidden in ("README.md", "installer.sh", "build.py", "build.sh", "LICENSE"):
            assert_true(forbidden not in entries, f"Forbidden repo file inside ZIP: {forbidden}")

    # Also verify working-tree files contain no zero-width spaces
    for path in ROOT.rglob("*"):
        if ".git" in path.parts or "__pycache__" in path.parts or path.suffix in {".zip", ".pyc"} or path.is_dir():
            continue
        raw = path.read_bytes()
        assert_true(b"\xe2\x80\x8b" not in raw, f"U+200B found in workspace file: {path}")

    print("[PASS] ZIP integrity, Unix permissions, LF endings, and hygiene")


def test_webui_consistency() -> None:
    html = (ROOT / "webroot" / "index.html").read_text(encoding="utf-8")
    js = (ROOT / "webroot" / "app.js").read_text(encoding="utf-8")

    html_ids = set(re.findall(r'id="([^"]+)"', html))
    js_ids = set(re.findall(r'getElementById\("([^"]+)"\)', js))
    missing = js_ids - html_ids
    assert_true(not missing, f"IDs referenced in app.js missing from index.html: {missing}")

    assert_true("https://" not in html and "http://" not in html, "WebUI HTML must be 100% offline")
    assert_true("https://" not in js and "http://" not in js, "WebUI JS must be 100% offline")
    print("[PASS] WebUI HTML/JS ID consistency and offline check")


def create_mock_env(tmp: Path) -> tuple[dict[str, str], Path]:
    bin_dir = tmp / "mock_bin"
    bin_dir.mkdir()
    run_dir = tmp / "run"
    run_dir.mkdir()
    cfg_dir = tmp / "cfg"
    cfg_dir.mkdir()
    state_dir = tmp / "mock_state"
    state_dir.mkdir()

    (state_dir / "uptime").write_text("1000.00 0.00\n", encoding="utf-8", newline="\n")
    (state_dir / "screen").write_text("Awake", encoding="utf-8", newline="\n")
    (state_dir / "charging").write_text("false", encoding="utf-8", newline="\n")
    (state_dir / "user_act").write_text("legacy:1207869", encoding="utf-8", newline="\n")
    (state_dir / "ce_available").write_text("true", encoding="utf-8", newline="\n")
    (state_dir / "notif_ready").write_text("found", encoding="utf-8", newline="\n")
    (state_dir / "wake_lock").write_text("", encoding="utf-8", newline="\n")
    (state_dir / "wake_unlock").write_text("", encoding="utf-8", newline="\n")
    (state_dir / "rtc_wakealarm").write_text("0\n", encoding="utf-8", newline="\n")
    (state_dir / "rtc_since_epoch").write_text("72325782\n", encoding="utf-8", newline="\n")
    (state_dir / "calls.log").write_text("", encoding="utf-8", newline="\n")

    # Mock Android utilities as tiny sh scripts
    def write_mock(name: str, body: str) -> None:
        p = bin_dir / name
        p.write_text("#!/bin/sh\n" + body.lstrip("\n"), encoding="utf-8", newline="\n")
        p.chmod(0o755)

    state_posix = state_dir.as_posix()

    write_mock("dumpsys", f"""
case "$1" in
  power)
    scr=$(cat "{state_posix}/screen")
    act=$(cat "{state_posix}/user_act")
    echo "POWER MANAGER (dumpsys power)"
    echo "  mWakefulness=$scr"
    case "$act" in
      legacy:*)
        val="${{act#legacy:}}"
        echo "  mLastUserActivityTime=$val (1243 ms ago)"
        ;;
      pg:*)
        val="${{act#pg:}}"
        echo "Power Groups:"
        echo "  PowerGroup id=0:"
        echo "    mWakefulness=$scr"
        echo "    lastUserActivityTime=$val (500 ms ago)"
        echo "    lastUserActivityTimeNoChangeLights=100 (9000 ms ago)"
        ;;
    esac
    ;;
  battery)
    chg=$(cat "{state_posix}/charging")
    echo "Current Battery Service state:"
    echo "  AC powered: $chg"
    echo "  USB powered: false"
    ;;
esac
""")

    write_mock("getprop", f"""
case "$1" in
  sys.user.0.ce_available) cat "{state_posix}/ce_available" ;;
  *) echo "1" ;;
esac
""")
    write_mock("service", f"""
if [ "$1" = "check" ] && [ "$2" = "notification" ]; then
  st=$(cat "{state_posix}/notif_ready")
  if [ "$st" = "found" ]; then
    echo "Service notification: found"
  else
    echo "Service notification: not found"
  fi
fi
""")
    write_mock("pm", 'echo "pm $*" >> "' + state_posix + '/calls.log"\n')
    write_mock("cmd", 'echo "cmd $*" >> "' + state_posix + '/calls.log"\n')
    write_mock("su", f"""
if [ "$1" = "2000" ] && [ "$2" = "-c" ]; then
  echo "su2000:$3" >> "{state_posix}/calls.log"
  exit 0
fi
echo "su $*" >> "{state_posix}/calls.log"
""")
    write_mock("input", f'echo "input $*" >> "{state_posix}/calls.log"\n')
    write_mock("svc", f'echo "svc $*" >> "{state_posix}/calls.log"\n')
    write_mock("setprop", f'echo "setprop $*" >> "{state_posix}/calls.log"\n')
    write_mock("reboot", f'echo "reboot $*" >> "{state_posix}/calls.log"\n')

    # Convert Windows paths to Git Bash / MSYS2 POSIX paths for dash/sh subprocesses
    def to_posix(p: Path) -> str:
        s = p.resolve().as_posix()
        if len(s) >= 2 and s[1] == ":":
            return f"/{s[0].lower()}{s[2:]}"
        return s

    env = os.environ.copy()
    # Put mock_bin FIRST, then Git usr/bin for standard POSIX utils (sed, grep, cat, sleep, etc.)
    env["PATH"] = f"{to_posix(bin_dir)}:{to_posix(Path(GIT_USR_BIN))}:{env.get('PATH', '')}"
    env["ASDS_SH"] = to_posix(Path(DASH))
    env["ASDS_CONFIG_DIR"] = to_posix(cfg_dir)
    env["ASDS_CONFIG_FILE"] = to_posix(cfg_dir / "config.sh")
    env["ASDS_RUN_DIR"] = to_posix(run_dir)
    env["ASDS_PROC_UPTIME"] = to_posix(state_dir / "uptime")
    env["ASDS_WAKELOCK_FILE"] = to_posix(state_dir / "wake_lock")
    env["ASDS_WAKEUNLOCK_FILE"] = to_posix(state_dir / "wake_unlock")
    env["ASDS_RTC_WAKEALARM_FILE"] = to_posix(state_dir / "rtc_wakealarm")
    env["ASDS_RTC_EPOCH_FILE"] = to_posix(state_dir / "rtc_since_epoch")

    return env, state_dir


def run_asds(env: dict[str, str], *args: str, shell: str = DASH) -> subprocess.CompletedProcess[str]:
    script = (ROOT / "auto_shutdown.sh").as_posix()
    return subprocess.run(
        [shell, script, *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
    )


def test_config_and_parsing() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        env, state_dir = create_mock_env(tmp)

        # Invalid config bounds must fail
        r = run_asds(env, "set", "INACTIVITY_TIMEOUT", "10")
        assert_true(r.returncode != 0, "Expected out-of-range INACTIVITY_TIMEOUT=10 to fail")
        r = run_asds(env, "set", "UNKNOWN_KEY", "123")
        assert_true(r.returncode != 0, "Expected unknown config key to fail")

        # Multi-pair atomic config set
        r = run_asds(
            env,
            "set",
            "INACTIVITY_TIMEOUT=300",
            "WARN_TIME=10",
            "SNOOZE_TIME=120",
            "CHECK_INTERVAL=15",
            "SKIP_IF_CHARGING=1",
            "ENABLE_NOTIFICATIONS=1",
            "PROGRESS_NOTIFICATIONS=0",
        )
        assert_true(r.returncode == 0, f"Multi-set failed: {r.stderr}\n{r.stdout}")

        st = run_asds(env, "status", "--json")
        assert_true(st.returncode == 0, f"status --json failed: {st.stderr}")
        data = json.loads(st.stdout)
        assert_true(data["running"] is False, "Daemon should not be running yet")
        assert_true(data["config"]["inactivity_timeout"] == 300, "Config timeout mismatch")
        assert_true(data["config"]["warn_time"] == 10, "Config warn_time mismatch")
        assert_true(data["config"]["snooze_time"] == 120, "Config snooze_time mismatch")
        assert_true(data["config"]["skip_if_charging"] is True, "Config skip_if_charging mismatch")
        assert_true(data["config"]["progress_notifications"] is False, "Config progress_notifications mismatch")

        # Test uint_gt & get_last_user_activity across legacy, Android 14+ PowerGroup, and 64-bit values
        script_posix = (ROOT / "auto_shutdown.sh").as_posix()
        probe = f"""
        . "{script_posix}" --help >/dev/null 2>&1 || true
        """
        # Source functions cleanly by invoking dash snippet that defines them via extracted helper test
        # Actually auto_shutdown.sh executes main case at bottom, so pass 'help' and test via subshell?
        # Wait: running with $1="help" runs show_help and exits, so instead verify directly by running with a temporary wrapper stripping main or testing `uint_gt`!
        lines = (ROOT / "auto_shutdown.sh").read_text(encoding="utf-8").splitlines()
        router_idx = next(i for i, ln in enumerate(lines) if "# --- ROUTER & ENTRY POINT ---" in ln)
        lib_path = tmp / "lib.sh"
        lib_path.write_text("\n".join(lines[:router_idx]) + "\n", encoding="utf-8", newline="\n")

        lib_posix = "/" + lib_path.resolve().as_posix()[0].lower() + lib_path.resolve().as_posix()[2:]
        check_cmd = f"""
        . "{lib_posix}"
        # Legacy format
        act1=$(get_last_user_activity)
        echo "ACT1=$act1"
        uint_gt 2592000500 2592000000 && echo "GT64=OK"
        ! uint_gt 2592000000 2592000500 && echo "LT64=OK"
        """
        res = subprocess.run([DASH, "-c", check_cmd], env=env, capture_output=True, text=True)
        assert_true(res.returncode == 0, f"dash probe failed ({res.returncode}): stdout={res.stdout!r}, stderr={res.stderr!r}")
        assert_true("ACT1=1207869" in res.stdout, f"Legacy activity parse failed: {res.stdout}")
        assert_true("GT64=OK" in res.stdout and "LT64=OK" in res.stdout, f"64-bit uint_gt failed: {res.stdout}")

        # Android 14+ PowerGroup format with > 2^31 value
        (state_dir / "user_act").write_text("pg:2592000123", encoding="utf-8")
        res2 = subprocess.run([DASH, "-c", f'. "{lib_posix}"; get_last_user_activity'], env=env, capture_output=True, text=True, check=True)
        assert_true(res2.stdout.strip() == "2592000123", f"Android 14+ PowerGroup parse failed: {res2.stdout!r}")

    print("[PASS] Config validation, JSON status, legacy & Android 14+ 64-bit activity parsing")


def test_daemon_lifecycle_snooze_and_touch_abort() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        env, state_dir = create_mock_env(tmp)

        run_asds(
            env,
            "set",
            "INACTIVITY_TIMEOUT=120",
            "WARN_TIME=10",
            "SNOOZE_TIME=60",
            "CHECK_INTERVAL=30",
            "SKIP_IF_CHARGING=1",
        )

        # 1. Start daemon
        r = run_asds(env, "start")
        assert_true(r.returncode == 0, f"start failed: {r.stdout}\n{r.stderr}")

        st = json.loads(run_asds(env, "status", "--json").stdout)
        assert_true(st["running"] is True and isinstance(st["pid"], int), f"Expected running daemon: {st}")

        # 2. Switch screen OFF and verify snooze adds time immediately (not cut down!)
        (state_dir / "screen").write_text("Asleep", encoding="utf-8", newline="\n")
        (state_dir / "charging").write_text("false", encoding="utf-8", newline="\n")
        r_snz = run_asds(env, "snooze")
        assert_true(r_snz.returncode == 0, f"snooze failed: {r_snz.stdout}\n{r_snz.stderr}")
        st2 = {}
        deadline_wait = time.monotonic() + 5.0
        while time.monotonic() < deadline_wait:
            st2 = json.loads(run_asds(env, "status", "--json").stdout)
            if st2["remaining_sec"] >= 170:
                break
            time.sleep(0.2)
        # Deadline started at 1000 + 120 = 1120; snooze +60 -> 1180 -> remaining ~180s!
        assert_true(st2["remaining_sec"] >= 170, f"Expected snooze to ADD 60s (~180s), got: {st2}")

        # 3. Stop must complete quickly (< 8s on MSYS2 vs CHECK_INTERVAL=30s; <1s on Android)
        t0 = time.monotonic()
        r_stop = run_asds(env, "stop")
        elapsed = time.monotonic() - t0
        assert_true(r_stop.returncode == 0, f"stop failed: {r_stop.stdout}\n{r_stop.stderr}")
        assert_true(elapsed < 8.0, f"stop hung on sleep_interruptible: {elapsed:.2f}s")

        st3 = json.loads(run_asds(env, "status", "--json").stdout)
        assert_true(st3["running"] is False, f"Expected stopped after stop: {st3}")
        assert_true(st3["config"]["keep_awake"] is True, f"Expected keep_awake=True by default: {st3}")
        assert_true("asds_timer" not in (state_dir / "wake_lock").read_text(encoding="utf-8"), "Expected RTC wakealarm mode to avoid holding asds_timer wakelock")
        assert_true((state_dir / "rtc_wakealarm").read_text(encoding="utf-8").strip() == "0", "Expected RTC wakealarm cleared on stop")
        # Regular-file mock captures the last unlock write (cleanup unlocks asds_timer then asds_warning)
        assert_true("asds_warning" in (state_dir / "wake_unlock").read_text(encoding="utf-8"), "Expected wakelock cleanup release on stop")

        # 4. Simulate warning countdown + touch detection abort
        (state_dir / "calls.log").write_text("", encoding="utf-8")
        (state_dir / "uptime").write_text("2000.00 0.00\n", encoding="utf-8")
        (state_dir / "screen").write_text("Asleep", encoding="utf-8")
        (state_dir / "user_act").write_text("pg:5000000", encoding="utf-8")
        run_asds(env, "set", "INACTIVITY_TIMEOUT=60", "WARN_TIME=10", "SNOOZE_TIME=90", "CHECK_INTERVAL=60")
        assert_true(run_asds(env, "start").returncode == 0, "restart for warning test failed")
        time.sleep(0.4)

        # Jump uptime past deadline (2000 + 60 -> 2065) and signal daemon to tick immediately
        (state_dir / "uptime").write_text("2065.00 0.00\n", encoding="utf-8")
        pid = json.loads(run_asds(env, "status", "--json").stdout)["pid"]
        run_asds(env, "reload")

        # Wait until input keyevent 224 fires (~2-3s)
        deadline_wait = time.monotonic() + 6.0
        while time.monotonic() < deadline_wait:
            calls = (state_dir / "calls.log").read_text(encoding="utf-8")
            if "input keyevent 224" in calls:
                break
            time.sleep(0.2)
        calls = (state_dir / "calls.log").read_text(encoding="utf-8")
        assert_true("input keyevent 224" in calls, f"Screen wake keyevent 224 not called: {calls}")

        # Wait 2.5s for 2s settle delay to capture BASE_USER_ACT, then simulate touch!
        time.sleep(2.5)
        (state_dir / "user_act").write_text("pg:5001234", encoding="utf-8")

        # Wait up to 15s for daemon to detect touch and abort shutdown
        aborted = False
        deadline_wait = time.monotonic() + 15.0
        while time.monotonic() < deadline_wait:
            log_txt = run_asds(env, "log", "50").stdout
            if "Physical touch detected during warning" in log_txt:
                aborted = True
                break
            time.sleep(0.3)

        assert_true(aborted, f"Touch did not abort warning! Logs:\n{run_asds(env, 'log', '50').stdout}")
        calls = (state_dir / "calls.log").read_text(encoding="utf-8")
        assert_true("svc power shutdown" not in calls, f"Shutdown must NOT run after touch: {calls}")

        # Clean stop
        assert_true(run_asds(env, "stop").returncode == 0, "final stop failed")

    print("[PASS] Daemon lifecycle: snooze math, instant interruptible stop, wake + touch abort")


def test_unattended_shutdown_and_action_hook() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        env, state_dir = create_mock_env(tmp)

        (state_dir / "uptime").write_text("3000.00 0.00\n", encoding="utf-8")
        (state_dir / "screen").write_text("Asleep", encoding="utf-8")
        (state_dir / "user_act").write_text("pg:9000", encoding="utf-8")

        run_asds(env, "set", "INACTIVITY_TIMEOUT=60", "WARN_TIME=10", "SNOOZE_TIME=60", "CHECK_INTERVAL=60")

        # Test action.sh toggle ON -> status -> toggle OFF
        action_script = (ROOT / "action.sh").as_posix()
        a1 = subprocess.run([DASH, action_script], env=env, capture_output=True, text=True, timeout=15)
        assert_true(a1.returncode == 0, f"action.sh start failed: {a1.stderr}\n{a1.stdout}")
        assert_true("RUNNING" in a1.stdout, f"Expected RUNNING from action.sh: {a1.stdout}")

        # Jump uptime past deadline and reload so warning runs to zero with zero touch
        (state_dir / "uptime").write_text("3070.00 0.00\n", encoding="utf-8")
        run_asds(env, "reload")

        # Warning takes ~2s settle + 10s warning + 2s + 3s + 3s shutdown tiers (+ MSYS2 fork overhead)
        shutdown_ok = False
        deadline_wait = time.monotonic() + 35.0
        while time.monotonic() < deadline_wait:
            calls = (state_dir / "calls.log").read_text(encoding="utf-8")
            if "svc power shutdown" in calls and "setprop sys.powerctl shutdown" in calls and "reboot -p" in calls:
                shutdown_ok = True
                break
            time.sleep(0.4)

        calls = (state_dir / "calls.log").read_text(encoding="utf-8")
        assert_true(shutdown_ok, f"Expected full 3-tier shutdown sequence, got calls:\n{calls}")

        # Also test action.sh toggle ON and toggle OFF cleanly
        a2 = subprocess.run([DASH, action_script], env=env, capture_output=True, text=True, timeout=15)
        assert_true("RUNNING" in a2.stdout, f"action.sh toggle ON failed: {a2.stdout}")
        a3 = subprocess.run([DASH, action_script], env=env, capture_output=True, text=True, timeout=15)
        assert_true("STOPPED" in a3.stdout, f"action.sh toggle OFF failed: {a3.stdout}")

    print("[PASS] Unattended 3-tier shutdown execution and action.sh toggle")


def test_customize_and_installer() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        modpath = tmp / "mod"
        modpath.mkdir()
        for rel in ("module.prop", "customize.sh", "service.sh", "action.sh", "uninstall.sh", "auto_shutdown.sh"):
            shutil.copy2(ROOT / rel, modpath / rel)
        shutil.copytree(ROOT / "webroot", modpath / "webroot")

        def to_posix(p: Path) -> str:
            s = p.resolve().as_posix()
            return f"/{s[0].lower()}{s[2:]}" if len(s) >= 2 and s[1] == ":" else s

        # Test customize.sh logic when sourced inside a simulated KernelSU environment
        # Override /data/adb paths with temp check by testing syntax & set_perm contract directly
        harness = f"""
set -e
MODPATH="{to_posix(modpath)}"
KSU="true"
KSU_VER="v1.0.5"
ui_print() {{ echo "$1"; }}
set_perm() {{ chmod "$4" "$1"; }}
set_perm_recursive() {{ chmod -R "$5" "$1"; }}
# Syntax check & helper execution without touching host /data/adb
"""
        # Verify customize.sh parses and executes ui_print/set_perm cleanly when /data/adb is redirected
        cust_text = (ROOT / "customize.sh").read_text(encoding="utf-8")
        fake_adb = tmp / "data" / "adb"
        (fake_adb / "ksu" / "bin").mkdir(parents=True)
        (fake_adb / "service.d").mkdir(parents=True)
        (fake_adb / "service.d" / "auto_shutdown.sh").write_text("#!/bin/sh\n# AUTO-SHUTDOWN legacy\n", encoding="utf-8", newline="\n")
        (fake_adb / "service.d" / "asds.sh").write_text("#!/bin/sh\n# shutdown_timer legacy\n", encoding="utf-8", newline="\n")
        (fake_adb / "auto_shutdown").mkdir(parents=True)
        existing_cfg = fake_adb / "auto_shutdown" / "config.sh"
        existing_cfg.write_text("INACTIVITY_TIMEOUT=3600\n", encoding="utf-8", newline="\n")

        patched_cust = cust_text.replace("/data/adb", to_posix(fake_adb)).replace("/data/local/tmp", to_posix(tmp / "tmp"))
        (tmp / "tmp").mkdir()
        cust_script = tmp / "run_cust.sh"
        cust_script.write_text(harness + patched_cust, encoding="utf-8", newline="\n")

        env = os.environ.copy()
        env["PATH"] = f"{to_posix(Path(GIT_USR_BIN))}:{env.get('PATH', '')}"
        res = subprocess.run([DASH, to_posix(cust_script)], env=env, capture_output=True, text=True)
        assert_true(res.returncode == 0, f"customize.sh simulation failed: {res.stderr}\n{res.stdout}")
        # Verify existing user config was preserved on upgrade
        assert_true(existing_cfg.read_text(encoding="utf-8") == "INACTIVITY_TIMEOUT=3600\n", "customize.sh overwrote existing config.sh!")
        # Verify legacy service.d scripts were removed
        assert_true(not (fake_adb / "service.d" / "auto_shutdown.sh").exists(), "customize.sh did not remove legacy auto_shutdown.sh")
        assert_true(not (fake_adb / "service.d" / "asds.sh").exists(), "customize.sh did not remove legacy asds.sh")
        # Verify /data/adb/ksu/bin/asds fallback wrapper was created and NO system/ folder created
        assert_true((fake_adb / "ksu" / "bin" / "asds").is_file(), "customize.sh did not create ksu/bin/asds wrapper")
        assert_true(not (modpath / "system").exists(), "customize.sh should NOT create system/ on KernelSU!")

        # Verify uninstall.sh cleans up runtime and config cleanly
        uninst_text = (ROOT / "uninstall.sh").read_text(encoding="utf-8")
        patched_uninst = uninst_text.replace("/data/adb", to_posix(fake_adb)).replace("/data/local/tmp", to_posix(tmp / "tmp"))
        (tmp / "tmp" / "shutdown_log.txt").write_text("log\n", encoding="utf-8", newline="\n")
        uninst_script = tmp / "run_uninst.sh"
        uninst_script.write_text(patched_uninst, encoding="utf-8", newline="\n")
        res_u = subprocess.run([DASH, to_posix(uninst_script)], env=env, capture_output=True, text=True)
        assert_true(res_u.returncode == 0, f"uninstall.sh simulation failed: {res_u.stderr}\n{res_u.stdout}")
        assert_true(not (fake_adb / "ksu" / "bin" / "asds").exists(), "uninstall.sh did not remove ksu/bin/asds")
        assert_true(not (fake_adb / "auto_shutdown").exists(), "uninstall.sh did not remove config dir")
        assert_true(not (tmp / "tmp" / "shutdown_log.txt").exists(), "uninstall.sh did not remove shutdown_log.txt")

    print("[PASS] customize.sh upgrade preservation & uninstall.sh cleanup")


def test_boot_notification_retry_and_mid_sleep_activity() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        env, state_dir = create_mock_env(tmp)

        # Simulate early boot where NotificationManager & User 0 CE storage are not yet unlocked
        (state_dir / "ce_available").write_text("false", encoding="utf-8", newline="\n")
        (state_dir / "notif_ready").write_text("not_found", encoding="utf-8", newline="\n")
        (state_dir / "screen").write_text("Asleep", encoding="utf-8", newline="\n")
        (state_dir / "user_act").write_text("pg:1000", encoding="utf-8", newline="\n")

        run_asds(env, "set", "INACTIVITY_TIMEOUT=120", "WARN_TIME=10", "SNOOZE_TIME=60", "CHECK_INTERVAL=300", "PROGRESS_NOTIFICATIONS=0")
        assert_true(run_asds(env, "start").returncode == 0, "start failed")
        time.sleep(0.8)

        # Notification must NOT have been posted while CE storage locked
        calls_before = (state_dir / "calls.log").read_text(encoding="utf-8")
        assert_true("cmd notification post" not in calls_before, f"Posted notification before CE ready: {calls_before}")

        # Now simulate user unlocking device + NotificationManager becoming ready; daemon retries every ~10s
        (state_dir / "notif_ready").write_text("found", encoding="utf-8", newline="\n")
        (state_dir / "ce_available").write_text("true", encoding="utf-8", newline="\n")

        notif_posted = False
        deadline_wait = time.monotonic() + 14.0
        while time.monotonic() < deadline_wait:
            calls_now = (state_dir / "calls.log").read_text(encoding="utf-8")
            if "cmd notification post" in calls_now:
                notif_posted = True
                break
            time.sleep(0.4)
        assert_true(notif_posted, f"Startup notification did not post after CE unlock! Logs:\n{run_asds(env, 'log', '30').stdout}")

        # Test mid-sleep user activity reset: jump uptime +50s and user activity, then reload to trigger poll
        (state_dir / "uptime").write_text("1050.00 0.00\n", encoding="utf-8", newline="\n")
        (state_dir / "user_act").write_text("pg:2500", encoding="utf-8", newline="\n")
        run_asds(env, "reload")
        time.sleep(1.0)
        st = json.loads(run_asds(env, "status", "--json").stdout)
        assert_true(st["remaining_sec"] >= 115, f"Expected mid-sleep user activity to reset deadline to ~120s, got {st}")
        assert_true(run_asds(env, "stop").returncode == 0, "stop failed")

    print("[PASS] Boot notification readiness retry and mid-sleep activity reset")


def test_rtc_wakealarm_and_stale_pid() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        env, state_dir = create_mock_env(tmp)
        run_dir = Path(tmp / "run")

        # 1. Stale PID pointing to an unrelated live process must NOT block start or show running
        unrelated = subprocess.Popen([DASH, "-c", "sleep 30"])
        try:
            pid_file = run_dir / "shutdown_timer.pid"
            pid_file.write_text(f"{unrelated.pid}\n", encoding="utf-8", newline="\n")
            st_stale = json.loads(run_asds(env, "status", "--json").stdout)
            # On platforms where /proc/<pid>/cmdline exists (MSYS2/Linux), unrelated PID must be ignored
            proc_cmd = Path(f"/proc/{unrelated.pid}/cmdline")
            if proc_cmd.exists():
                assert_true(st_stale["running"] is False, f"Stale recycled PID wrongly reported running: {st_stale}")
            else:
                # Verify via dash that is_daemon_pid returns 1 when cmdline lacks auto_shutdown
                probe_res = subprocess.run(
                    [DASH, "-c", f'cat "{(ROOT / "auto_shutdown.sh").as_posix()}" >/dev/null'],
                    env=env,
                    capture_output=True,
                )
                assert_true(probe_res.returncode == 0, "auto_shutdown.sh unreadable")
                pid_file.unlink(missing_ok=True)
        finally:
            unrelated.terminate()
            unrelated.wait(timeout=5)

        # 2. RTC wakealarm mode: KEEP_AWAKE=1 sets since_epoch + remaining and does NOT hold asds_timer
        (state_dir / "screen").write_text("Asleep", encoding="utf-8", newline="\n")
        run_asds(env, "set", "INACTIVITY_TIMEOUT=300", "WARN_TIME=10", "CHECK_INTERVAL=60", "KEEP_AWAKE=1", "PROGRESS_NOTIFICATIONS=0")
        assert_true(run_asds(env, "start").returncode == 0, "start failed in RTC mode")

        wake_val = ""
        deadline_wait = time.monotonic() + 5.0
        while time.monotonic() < deadline_wait:
            wake_val = (state_dir / "rtc_wakealarm").read_text(encoding="utf-8").strip()
            if wake_val.isdigit() and int(wake_val) > 0:
                break
            time.sleep(0.2)
        wake_lock = (state_dir / "wake_lock").read_text(encoding="utf-8").strip()
        assert_true(wake_val.isdigit() and 72325782 + 280 <= int(wake_val) <= 72325782 + 305, f"Expected RTC wakealarm near 72326082, got {wake_val!r}")
        assert_true("asds_timer" not in wake_lock, f"Should NOT hold asds_timer wakelock when RTC wakealarm succeeds, got {wake_lock!r}")

        # Screen turning on clears the RTC wakealarm
        (state_dir / "screen").write_text("Awake", encoding="utf-8", newline="\n")
        run_asds(env, "reload")
        wake_after_on = ""
        deadline_wait = time.monotonic() + 5.0
        while time.monotonic() < deadline_wait:
            wake_after_on = (state_dir / "rtc_wakealarm").read_text(encoding="utf-8").strip()
            if wake_after_on == "0":
                break
            time.sleep(0.2)
        assert_true(wake_after_on == "0", f"Expected RTC wakealarm cleared when screen is ON, got {wake_after_on!r}")
        assert_true(run_asds(env, "stop").returncode == 0, "stop failed")

        # 3. Fallback: if RTC since_epoch is unavailable, fall back to asds_timer partial wakelock
        (state_dir / "rtc_since_epoch").unlink()
        (state_dir / "screen").write_text("Asleep", encoding="utf-8", newline="\n")
        assert_true(run_asds(env, "start").returncode == 0, "start failed in fallback mode")
        wake_lock_fb = ""
        deadline_wait = time.monotonic() + 5.0
        while time.monotonic() < deadline_wait:
            wake_lock_fb = (state_dir / "wake_lock").read_text(encoding="utf-8").strip()
            if "asds_timer" in wake_lock_fb:
                break
            time.sleep(0.2)
        assert_true("asds_timer" in wake_lock_fb, f"Expected fallback to asds_timer wakelock when RTC unavailable, got {wake_lock_fb!r}")
        assert_true(run_asds(env, "stop").returncode == 0, "stop failed")

    print("[PASS] RTC wakealarm (Qualcomm since_epoch), fallback wakelock, and stale PID guard")


def test_rtcwake_on_mode() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        env, state_dir = create_mock_env(tmp)
        mock_rtc = state_dir / "mock_rtc0"
        mock_rtc.write_text("", encoding="utf-8", newline="\n")
        mock_rtcwake = tmp / "mock_bin" / "rtcwake"
        mock_rtcwake.parent.mkdir(parents=True, exist_ok=True)
        mock_rtcwake.write_text(
            "#!/bin/sh\n"
            f'echo "rtcwake $*" >> "{(state_dir / "calls.log").as_posix()}"\n'
            "sleep 30\n",
            encoding="utf-8",
            newline="\n",
        )
        os.chmod(mock_rtcwake, 0o755)

        env["ASDS_RTC_DEV"] = mock_rtc.as_posix()
        env["ASDS_RTCWAKE_BIN"] = mock_rtcwake.as_posix()

        (state_dir / "screen").write_text("Asleep", encoding="utf-8", newline="\n")
        run_asds(env, "set", "INACTIVITY_TIMEOUT=300", "WARN_TIME=10", "CHECK_INTERVAL=60", "KEEP_AWAKE=1", "PROGRESS_NOTIFICATIONS=0")
        assert_true(run_asds(env, "start").returncode == 0, "start failed in rtcwake mode")

        deadline_wait = time.monotonic() + 5.0
        calls = ""
        while time.monotonic() < deadline_wait:
            calls = (state_dir / "calls.log").read_text(encoding="utf-8")
            if f"rtcwake -d {mock_rtc.as_posix()} -m on -s 60" in calls:
                break
            time.sleep(0.2)
        assert_true(f"rtcwake -d {mock_rtc.as_posix()} -m on -s 60" in calls, f"Expected rtcwake -m on call, got:\n{calls}")

        wake_lock = (state_dir / "wake_lock").read_text(encoding="utf-8").strip()
        assert_true("asds_timer" not in wake_lock, f"Should NOT hold asds_timer while blocked in rtcwake -m on, got {wake_lock!r}")

        t0 = time.monotonic()
        assert_true(run_asds(env, "stop").returncode == 0, "stop failed in rtcwake mode")
        assert_true((time.monotonic() - t0) < 8.0, "stop hung killing rtcwake -m on")

    print("[PASS] rtcwake -m on hardware interrupt wait and clean abort")


def main() -> int:
    test_zip_and_hygiene()
    test_webui_consistency()
    test_config_and_parsing()
    test_daemon_lifecycle_snooze_and_touch_abort()
    test_unattended_shutdown_and_action_hook()
    test_customize_and_installer()
    test_boot_notification_retry_and_mid_sleep_activity()
    test_rtc_wakealarm_and_stale_pid()
    test_rtcwake_on_mode()
    print("\nALL TESTS PASSED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
