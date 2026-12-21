(() => {
  const ASDS_CMD =
    'SCRIPT="/data/adb/modules/auto_shutdown/auto_shutdown.sh"; ' +
    '[ -f "$SCRIPT" ] || SCRIPT="/data/adb/modules_update/auto_shutdown/auto_shutdown.sh"; ' +
    '/system/bin/sh "$SCRIPT"';

  let cbSeq = 0;
  let currentStatus = null;
  let configDirty = false;
  let pollTimer = null;
  let tickTimer = null;

  // Demo state used only when opened in a desktop browser outside KernelSU
  const mockState = {
    version: "v2.3.0",
    running: true,
    pid: 4824,
    screen_on: false,
    charging: false,
    warning_active: false,
    warning_remaining_sec: 0,
    inactive_sec: 2700,
    remaining_sec: 6300,
    uptime_sec: 12450,
    config: {
      inactivity_timeout: 9000,
      warn_time: 60,
      snooze_time: 1200,
      check_interval: 900,
      skip_if_charging: false,
      enable_notifications: true,
      progress_notifications: true,
      keep_awake: true
    }
  };

  function hasKsuBridge() {
    return typeof window.ksu !== "undefined" && typeof window.ksu.exec === "function";
  }

  function showToast(msg) {
    if (typeof window.ksu !== "undefined" && typeof window.ksu.toast === "function") {
      try {
        window.ksu.toast(msg);
        return;
      } catch (_) {}
    }
    const toast = document.getElementById("toast");
    toast.textContent = msg;
    toast.classList.remove("hidden");
    clearTimeout(showToast._timer);
    showToast._timer = setTimeout(() => toast.classList.add("hidden"), 2500);
  }

  function mockExec(command) {
    if (command.includes("status --json")) {
      return Promise.resolve({ errno: 0, stdout: JSON.stringify(mockState), stderr: "" });
    }
    if (command.includes(" snooze")) {
      mockState.remaining_sec += mockState.config.snooze_time;
      return Promise.resolve({ errno: 0, stdout: "[+] Snooze signal sent.", stderr: "" });
    }
    if (command.includes(" start")) {
      mockState.running = true;
      mockState.remaining_sec = mockState.config.inactivity_timeout;
      return Promise.resolve({ errno: 0, stdout: "[+] Daemon started.", stderr: "" });
    }
    if (command.includes(" stop")) {
      mockState.running = false;
      mockState.remaining_sec = 0;
      return Promise.resolve({ errno: 0, stdout: "[+] Daemon stopped.", stderr: "" });
    }
    if (command.includes(" restart")) {
      mockState.running = true;
      mockState.remaining_sec = mockState.config.inactivity_timeout;
      return Promise.resolve({ errno: 0, stdout: "[+] Daemon restarted.", stderr: "" });
    }
    if (command.includes(" log ")) {
      return Promise.resolve({
        errno: 0,
        stdout: "[2026-12-02 15:00:00] Shutdown daemon active (PID: 4824). Timeout: 9000s, Poll: 900s.",
        stderr: ""
      });
    }
    if (command.includes(" clear-log")) {
      return Promise.resolve({ errno: 0, stdout: "[+] Log cleared.", stderr: "" });
    }
    if (command.includes(" set ")) {
      return Promise.resolve({ errno: 0, stdout: "[+] Saved configuration.", stderr: "" });
    }
    return Promise.resolve({ errno: 0, stdout: "", stderr: "" });
  }

  function execShell(command, options = {}) {
    if (!hasKsuBridge()) {
      return mockExec(command);
    }
    return new Promise((resolve) => {
      const cbName = `__asds_cb_${Date.now()}_${++cbSeq}`;
      let done = false;
      const finish = (errno, stdout, stderr) => {
        if (done) return;
        done = true;
        try {
          delete window[cbName];
        } catch (_) {
          window[cbName] = undefined;
        }
        resolve({
          errno: typeof errno === "number" ? errno : 0,
          stdout: typeof stdout === "string" ? stdout : "",
          stderr: typeof stderr === "string" ? stderr : ""
        });
      };
      window[cbName] = (errno, stdout, stderr) => finish(errno, stdout, stderr);
      try {
        const ret = window.ksu.exec(command, JSON.stringify(options), cbName);
        if (ret && typeof ret.then === "function") {
          ret.then(
            (res) => finish(res?.errno ?? 0, res?.stdout ?? "", res?.stderr ?? ""),
            (err) => finish(1, "", err?.message || String(err))
          );
        }
      } catch (err) {
        finish(1, "", err?.message || String(err));
      }
    });
  }

  function runAsds(subcmd) {
    return execShell(`${ASDS_CMD} ${subcmd}`);
  }

  function formatDuration(totalSecs) {
    const secs = Math.max(0, Math.floor(totalSecs || 0));
    const h = Math.floor(secs / 3600);
    const m = Math.floor((secs % 3600) / 60);
    const s = secs % 60;
    const pad = (n) => String(n).padStart(2, "0");
    return h > 0 ? `${h}h ${pad(m)}m ${pad(s)}s` : `${pad(m)}m ${pad(s)}s`;
  }

  function renderStatus(data) {
    currentStatus = data;
    document.getElementById("versionBadge").textContent = data.version || "v2.3.0";

    const pill = document.getElementById("statusPill");
    const btnToggle = document.getElementById("btnToggle");
    const btnSnooze = document.getElementById("btnSnooze");
    const warningBanner = document.getElementById("warningBanner");

    if (data.running) {
      pill.textContent = "RUNNING";
      pill.className = "pill pill-running";
      btnToggle.textContent = "Stop Daemon";
      btnSnooze.disabled = false;
    } else {
      pill.textContent = "STOPPED";
      pill.className = "pill pill-stopped";
      btnToggle.textContent = "Start Daemon";
      btnSnooze.disabled = true;
    }

    if (data.warning_active) {
      warningBanner.classList.remove("hidden");
      document.getElementById("warnCountdown").textContent = data.warning_remaining_sec;
    } else {
      warningBanner.classList.add("hidden");
    }

    const remEl = document.getElementById("remainingDisplay");
    const detailEl = document.getElementById("stateDetail");

    if (!data.running) {
      remEl.textContent = "Stopped";
      detailEl.textContent = "Daemon is inactive. Tap Start Daemon to resume monitoring.";
    } else if (data.warning_active) {
      remEl.textContent = `${data.warning_remaining_sec}s`;
      detailEl.textContent = "Warning active on screen — touch screen or Snooze to cancel.";
    } else if (data.config.skip_if_charging && data.charging) {
      remEl.textContent = "Paused";
      detailEl.textContent = "Device is charging and Skip While Charging is enabled.";
    } else if (data.screen_on) {
      remEl.textContent = formatDuration(data.config.inactivity_timeout);
      detailEl.textContent = "Screen is ON — countdown resets until display turns off.";
    } else {
      remEl.textContent = formatDuration(data.remaining_sec);
      detailEl.textContent = "Screen is OFF — counting down to warning alert.";
    }

    document.getElementById("screenState").textContent = data.screen_on ? "Awake" : "Asleep";
    document.getElementById("powerState").textContent = data.charging ? "Charging" : "Battery";
    document.getElementById("inactiveDisplay").textContent = data.running
      ? formatDuration(data.inactive_sec)
      : "--";
    document.getElementById("pidDisplay").textContent = data.pid ? String(data.pid) : "--";

    const snoozeMins = Math.max(1, Math.round((data.config.snooze_time || 1200) / 60));
    document.getElementById("snoozeBtnMins").textContent = String(snoozeMins);

    if (!configDirty) {
      document.getElementById("cfgTimeoutMins").value = Math.round(data.config.inactivity_timeout / 60);
      document.getElementById("cfgWarnSecs").value = data.config.warn_time;
      document.getElementById("cfgSnoozeMins").value = Math.round(data.config.snooze_time / 60);
      document.getElementById("cfgCheckMins").value = Math.round(data.config.check_interval / 60);
      document.getElementById("cfgSkipCharging").checked = Boolean(data.config.skip_if_charging);
      document.getElementById("cfgEnableNotifs").checked = Boolean(data.config.enable_notifications);
      document.getElementById("cfgProgressNotifs").checked = Boolean(data.config.progress_notifications);
      document.getElementById("cfgKeepAwake").checked = data.config.keep_awake !== false;
    }
  }

  async function refreshStatus() {
    const res = await runAsds("status --json");
    if (res.errno === 0 && res.stdout.trim()) {
      try {
        const parsed = JSON.parse(res.stdout);
        renderStatus(parsed);
        return;
      } catch (e) {
        showToast("Failed to parse daemon status");
      }
    } else if (res.stderr) {
      showToast(res.stderr.trim());
    }
  }

  async function refreshLogs() {
    const res = await runAsds("log 40");
    const box = document.getElementById("logOutput");
    box.textContent = res.stdout.trim() || "[No logs yet]";
    box.scrollTop = box.scrollHeight;
  }

  async function handleAction(cmd, successMsg) {
    const res = await runAsds(cmd);
    if (res.errno === 0) {
      showToast(successMsg);
    } else {
      showToast(res.stderr.trim() || res.stdout.trim() || `Command failed (${res.errno})`);
    }
    await refreshStatus();
    await refreshLogs();
  }

  function startTimers() {
    clearInterval(pollTimer);
    clearInterval(tickTimer);
    pollTimer = setInterval(refreshStatus, 5000);
    tickTimer = setInterval(() => {
      if (!currentStatus || !currentStatus.running) return;
      if (currentStatus.screen_on || (currentStatus.config.skip_if_charging && currentStatus.charging)) {
        return;
      }
      if (currentStatus.warning_active && currentStatus.warning_remaining_sec > 0) {
        currentStatus.warning_remaining_sec -= 1;
      } else if (currentStatus.remaining_sec > 0) {
        currentStatus.remaining_sec -= 1;
        currentStatus.inactive_sec += 1;
      }
      renderStatus(currentStatus);
    }, 1000);
  }

  function init() {
    if (!hasKsuBridge()) {
      document.getElementById("demoBanner").classList.remove("hidden");
    }

    document.getElementById("btnSnooze").addEventListener("click", () =>
      handleAction("snooze", "Shutdown snoozed")
    );
    document.getElementById("btnToggle").addEventListener("click", () => {
      const action = currentStatus?.running ? "stop" : "start";
      const msg = action === "stop" ? "Daemon stopped" : "Daemon started";
      handleAction(action, msg);
    });
    document.getElementById("btnRestart").addEventListener("click", () =>
      handleAction("restart", "Daemon restarted")
    );
    document.getElementById("btnRefresh").addEventListener("click", () => {
      refreshStatus();
      refreshLogs();
      showToast("Refreshed");
    });

    document.getElementById("btnRefreshLogs").addEventListener("click", refreshLogs);
    document.getElementById("btnClearLogs").addEventListener("click", () =>
      handleAction("clear-log", "Logs cleared")
    );

    const form = document.getElementById("configForm");
    form.addEventListener("input", () => {
      configDirty = true;
    });

    document.querySelectorAll(".chip[data-timeout]").forEach((btn) => {
      btn.addEventListener("click", () => {
        document.getElementById("cfgTimeoutMins").value = btn.dataset.timeout;
        configDirty = true;
      });
    });

    form.addEventListener("submit", async (ev) => {
      ev.preventDefault();
      const numOr = (id, min, fallback) => {
        const v = Math.round(Number(document.getElementById(id).value));
        return Number.isFinite(v) && v >= min ? v : fallback;
      };
      const timeoutSecs = numOr("cfgTimeoutMins", 1, 150) * 60;
      const warnSecs = numOr("cfgWarnSecs", 10, 60);
      const snoozeSecs = numOr("cfgSnoozeMins", 1, 20) * 60;
      const checkSecs = numOr("cfgCheckMins", 1, 15) * 60;
      const skipChg = document.getElementById("cfgSkipCharging").checked ? 1 : 0;
      const enableNotif = document.getElementById("cfgEnableNotifs").checked ? 1 : 0;
      const progNotif = document.getElementById("cfgProgressNotifs").checked ? 1 : 0;
      const keepAwake = document.getElementById("cfgKeepAwake").checked ? 1 : 0;

      const args = [
        `INACTIVITY_TIMEOUT=${timeoutSecs}`,
        `WARN_TIME=${warnSecs}`,
        `SNOOZE_TIME=${snoozeSecs}`,
        `CHECK_INTERVAL=${checkSecs}`,
        `SKIP_IF_CHARGING=${skipChg}`,
        `ENABLE_NOTIFICATIONS=${enableNotif}`,
        `PROGRESS_NOTIFICATIONS=${progNotif}`,
        `KEEP_AWAKE=${keepAwake}`
      ].join(" ");

      const res = await runAsds(`set ${args}`);
      if (res.errno === 0) {
        configDirty = false;
        showToast("Settings saved & applied");
        await refreshStatus();
        await refreshLogs();
      } else {
        showToast(res.stderr.trim() || "Failed to save settings");
      }
    });

    refreshStatus();
    refreshLogs();
    startTimers();
  }

  document.addEventListener("DOMContentLoaded", init);
})();
