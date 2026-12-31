#!/system/bin/sh
# =============================================================================
# AUTO-SHUTDOWN DAEMON & CONTROLLER (ASDS)
# Platform: Android 10 - 17 / LineageOS 24
# Supported Root Environments: KernelSU / KernelSU-Next / BakaSU / APatch / Magisk
# =============================================================================

unset ASH_STANDALONE
export PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"
SH_BIN="${ASDS_SH:-/system/bin/sh}"
[ -x "$SH_BIN" ] || SH_BIN="$(command -v sh)"

ASDS_VERSION="v2.4.3"

case "$0" in
    */*) MODDIR="${0%/*}" ;;
    *)   MODDIR="." ;;
esac

# --- DEFAULT CONFIGURATION ---
DEFAULT_INACTIVITY_TIMEOUT=9000       # 2.5 Hours (9000 seconds)
DEFAULT_WARN_TIME=60                  # 60s countdown warning before shutdown
DEFAULT_SNOOZE_TIME=1200              # 20m snooze duration
DEFAULT_CHECK_INTERVAL=900            # Polling interval: 15 minutes (900 seconds)
DEFAULT_SKIP_IF_CHARGING=0            # 1 = Do not shutdown while charging
DEFAULT_ENABLE_NOTIFICATIONS=1        # 1 = Show status-bar notifications via UID 2000
DEFAULT_PROGRESS_NOTIFICATIONS=1      # 1 = Update notification on idle poll ticks
DEFAULT_KEEP_AWAKE=1                  # 1 = Hold partial wakelock while idle so timer fires on time

INACTIVITY_TIMEOUT="$DEFAULT_INACTIVITY_TIMEOUT"
WARN_TIME="$DEFAULT_WARN_TIME"
SNOOZE_TIME="$DEFAULT_SNOOZE_TIME"
CHECK_INTERVAL="$DEFAULT_CHECK_INTERVAL"
SKIP_IF_CHARGING="$DEFAULT_SKIP_IF_CHARGING"
ENABLE_NOTIFICATIONS="$DEFAULT_ENABLE_NOTIFICATIONS"
PROGRESS_NOTIFICATIONS="$DEFAULT_PROGRESS_NOTIFICATIONS"
KEEP_AWAKE="$DEFAULT_KEEP_AWAKE"

# Persistent config & runtime state paths (overridable for testing)
CONFIG_DIR="${ASDS_CONFIG_DIR:-/data/adb/auto_shutdown}"
CONFIG_FILE="${ASDS_CONFIG_FILE:-$CONFIG_DIR/config.sh}"
RUN_DIR="${ASDS_RUN_DIR:-/data/local/tmp}"
PROC_UPTIME_FILE="${ASDS_PROC_UPTIME:-/proc/uptime}"
WAKELOCK_FILE="${ASDS_WAKELOCK_FILE:-/sys/power/wake_lock}"
WAKEUNLOCK_FILE="${ASDS_WAKEUNLOCK_FILE:-/sys/power/wake_unlock}"
RTC_WAKEALARM_FILE="${ASDS_RTC_WAKEALARM_FILE:-/sys/class/rtc/rtc0/wakealarm}"
RTC_EPOCH_FILE="${ASDS_RTC_EPOCH_FILE:-/sys/class/rtc/rtc0/since_epoch}"
RTC_DEV="${ASDS_RTC_DEV:-/dev/rtc0}"
RTCWAKE_BIN="${ASDS_RTCWAKE_BIN:-$(command -v rtcwake 2>/dev/null)}"
TIMER_WAKELOCK="asds_timer"
WARN_WAKELOCK="asds_warning"
LOG_MAX_LINES="${ASDS_LOG_MAX_LINES:-500}"

LOG_FILE="$RUN_DIR/shutdown_log.txt"
STOP_FILE="$RUN_DIR/stop_shutdown_timer"
SNOOZE_FILE="$RUN_DIR/snooze_shutdown_timer"
RELOAD_FILE="$RUN_DIR/reload_shutdown_timer"
PID_FILE="$RUN_DIR/shutdown_timer.pid"
STATE_FILE="$RUN_DIR/shutdown_last_active"
DEADLINE_FILE="$RUN_DIR/shutdown_deadline"
WARN_FILE="$RUN_DIR/shutdown_warning"

SLEEP_PID=""
WAKE_PENDING=0

# --- CORE UTILITIES ---

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

# Compare non-negative decimal integers ($1 > $2) safely even past 32-bit limits
uint_gt() {
    _a="$1"
    _b="$2"
    is_uint "$_a" && is_uint "$_b" || return 1
    while [ "${_a#0}" != "$_a" ] && [ "${#_a}" -gt 1 ]; do _a="${_a#0}"; done
    while [ "${_b#0}" != "$_b" ] && [ "${#_b}" -gt 1 ]; do _b="${_b#0}"; done
    if [ "${#_a}" -ne "${#_b}" ]; then
        [ "${#_a}" -gt "${#_b}" ]
        return $?
    fi
    [ "$_a" = "$_b" ] && return 1
    _first=$(printf '%s\n%s\n' "$_a" "$_b" | sort | head -n1)
    [ "$_first" = "$_b" ]
}

sh_quote() {
    printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
}

write_atomic() {
    _target="$1"
    _content="$2"
    _tmp="${_target}.tmp.$$"
    printf '%s\n' "$_content" > "$_tmp" && mv -f "$_tmp" "$_target"
}

log_msg() {
    mkdir -p "$RUN_DIR" 2>/dev/null
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >> "$LOG_FILE"
    if [ -f "$LOG_FILE" ]; then
        _lines=$(wc -l < "$LOG_FILE" 2>/dev/null | tr -d ' ')
        if is_uint "$_lines" && [ "$_lines" -gt "$LOG_MAX_LINES" ]; then
            _keep=$(( LOG_MAX_LINES / 2 ))
            [ "$_keep" -lt 50 ] && _keep=50
            tail -n "$_keep" "$LOG_FILE" > "${LOG_FILE}.tmp.$$" 2>/dev/null \
                && mv -f "${LOG_FILE}.tmp.$$" "$LOG_FILE"
        fi
    fi
}

get_boottime_sec() {
    # /proc/uptime accurately tracks elapsed seconds across kernel deep sleep
    if [ -r "$PROC_UPTIME_FILE" ]; then
        read -r _up _ < "$PROC_UPTIME_FILE"
        _up="${_up%%.*}"
        if is_uint "$_up"; then
            printf '%s\n' "$_up"
            return 0
        fi
    fi
    date +%s
}

get_last_user_activity() {
    # Supports both legacy (mLastUserActivityTime=) and Android 14+ PowerGroup (lastUserActivityTime=)
    dumpsys power 2>/dev/null \
        | sed -n \
            -e 's/.*[lL]astUserActivityTime[=:][ ]*\([0-9][0-9]*\).*/\1/p' \
            -e 's/.*[lL]astUserActivityTimeNoChangeLights[=:][ ]*\([0-9][0-9]*\).*/\1/p' \
        | {
            _max=""
            while IFS= read -r _val; do
                is_uint "$_val" || continue
                if [ -z "$_max" ] || uint_gt "$_val" "$_max"; then
                    _max="$_val"
                fi
            done
            [ -n "$_max" ] && printf '%s\n' "$_max"
        }
}

is_notif_ready() {
    if command -v service >/dev/null 2>&1; then
        _svc=$(service check notification 2>/dev/null)
        case "$_svc" in
            *found*)
                case "$_svc" in
                    *"not found"*) return 1 ;;
                esac
                ;;
            *) return 1 ;;
        esac
    fi
    _ce=$(getprop sys.user.0.ce_available 2>/dev/null)
    if [ -n "$_ce" ] && [ "$_ce" != "true" ] && [ "$_ce" != "1" ]; then
        return 1
    fi
    return 0
}

grant_notif_perms() {
    pm grant com.android.shell android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
    cmd appops set com.android.shell POST_NOTIFICATION allow >/dev/null 2>&1 || true
}

send_notif() {
    [ "$ENABLE_NOTIFICATIONS" -eq 1 ] || return 0
    _title=$(sh_quote "$1")
    _body=$(sh_quote "$2")
    _cmd="cmd notification post -i @android:drawable/stat_sys_warning -S bigtext -t $_title 'autoshutdown' $_body"
    if su 2000 -c "$_cmd" >/dev/null 2>&1; then
        return 0
    fi
    if su shell -c "$_cmd" >/dev/null 2>&1; then
        return 0
    fi
    for _bb in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox "$(command -v busybox 2>/dev/null)"; do
        if [ -n "$_bb" ] && [ -x "$_bb" ]; then
            if "$_bb" setuidgid 2000 "$SH_BIN" -c "$_cmd" >/dev/null 2>&1; then
                return 0
            fi
        fi
    done
    # Avoid bare root `cmd notification post` (exits 0 on Android 14+ without posting)
    if [ "$(id -u)" -ne 0 ]; then
        cmd notification post -i @android:drawable/stat_sys_warning -S bigtext -t "$1" 'autoshutdown' "$2" >/dev/null 2>&1
        return $?
    fi
    return 1
}

is_screen_on() {
    dumpsys power 2>/dev/null | grep -Eq "mWakefulness=Awake|Display Power: state=ON"
}

is_charging() {
    dumpsys battery 2>/dev/null | grep -Eqi "(AC|USB|Wireless|Dock) powered: true"
}

execute_shutdown() {
    log_msg "Initiating power off..."
    send_notif "Auto-Shutdown" "Shutting down device now..."
    sleep 2

    # Tier 1: Clean framework shutdown (triggers standard power-off animation)
    svc power shutdown >/dev/null 2>&1
    sleep 3

    # Tier 2: Android init powerctl disk sync & unmount
    setprop sys.powerctl shutdown >/dev/null 2>&1
    sleep 3

    # Tier 3: Direct kernel power-off fallback
    /system/bin/reboot -p >/dev/null 2>&1 || reboot -p
}

is_daemon_pid() {
    _dpid="$1"
    is_uint "$_dpid" && kill -0 "$_dpid" 2>/dev/null || return 1
    if [ -r "/proc/$_dpid/cmdline" ]; then
        _dcmd=$(tr '\0' ' ' < "/proc/$_dpid/cmdline" 2>/dev/null || true)
        case "$_dcmd" in
            *auto_shutdown*) return 0 ;;
            *) return 1 ;;
        esac
    fi
    return 0
}

get_daemon_pid() {
    if [ -f "$PID_FILE" ]; then
        _pid=$(cat "$PID_FILE" 2>/dev/null)
        if is_daemon_pid "$_pid"; then
            printf '%s\n' "$_pid"
            return 0
        fi
    fi
    return 1
}

# --- CONFIGURATION MANAGEMENT ---

acquire_wakelock() {
    [ -w "$WAKELOCK_FILE" ] || return 0
    printf '%s\n' "$1" > "$WAKELOCK_FILE" 2>/dev/null || true
}

release_wakelock() {
    [ -w "$WAKEUNLOCK_FILE" ] || return 0
    printf '%s\n' "$1" > "$WAKEUNLOCK_FILE" 2>/dev/null || true
}

clear_rtc_wakealarm() {
    [ -w "$RTC_WAKEALARM_FILE" ] || return 1
    printf '0\n' > "$RTC_WAKEALARM_FILE" 2>/dev/null || return 1
    return 0
}

# Schedule a one-shot hardware RTC wakealarm using since_epoch so Qualcomm
# offset RTCs (e.g. pm8953_rtc stuck in 1972) wake at the exact delay.
set_rtc_wakealarm() {
    _delay="$1"
    is_uint "$_delay" && [ "$_delay" -gt 0 ] || return 1
    [ -w "$RTC_WAKEALARM_FILE" ] || return 1
    [ -r "$RTC_EPOCH_FILE" ] || return 1
    _rtc_now=$(cat "$RTC_EPOCH_FILE" 2>/dev/null)
    is_uint "$_rtc_now" || return 1
    printf '0\n' > "$RTC_WAKEALARM_FILE" 2>/dev/null || return 1
    _rtc_target=$(( _rtc_now + _delay ))
    printf '%s\n' "$_rtc_target" > "$RTC_WAKEALARM_FILE" 2>/dev/null || return 1
    return 0
}

# Keep timer accurate across deep sleep. Prefer a zero-drain RTC wakealarm;
# fall back to a partial wakelock only if RTC wakealarm is unavailable.
arm_idle_wake() {
    _arm_secs="$1"
    if [ "$KEEP_AWAKE" -eq 1 ]; then
        if set_rtc_wakealarm "$_arm_secs"; then
            release_wakelock "$TIMER_WAKELOCK"
        else
            acquire_wakelock "$TIMER_WAKELOCK"
        fi
    else
        clear_rtc_wakealarm >/dev/null 2>&1 || true
        release_wakelock "$TIMER_WAKELOCK"
    fi
}

reset_config_defaults() {
    INACTIVITY_TIMEOUT="$DEFAULT_INACTIVITY_TIMEOUT"
    WARN_TIME="$DEFAULT_WARN_TIME"
    SNOOZE_TIME="$DEFAULT_SNOOZE_TIME"
    CHECK_INTERVAL="$DEFAULT_CHECK_INTERVAL"
    SKIP_IF_CHARGING="$DEFAULT_SKIP_IF_CHARGING"
    ENABLE_NOTIFICATIONS="$DEFAULT_ENABLE_NOTIFICATIONS"
    PROGRESS_NOTIFICATIONS="$DEFAULT_PROGRESS_NOTIFICATIONS"
    KEEP_AWAKE="$DEFAULT_KEEP_AWAKE"
}

apply_config_pair() {
    _k="$1"
    _v="$2"
    is_uint "$_v" || return 1
    case "$_k" in
        INACTIVITY_TIMEOUT)
            [ "$_v" -ge 60 ] || return 1
            INACTIVITY_TIMEOUT="$_v"
            ;;
        WARN_TIME)
            [ "$_v" -ge 10 ] || return 1
            WARN_TIME="$_v"
            ;;
        SNOOZE_TIME)
            [ "$_v" -ge 60 ] || return 1
            SNOOZE_TIME="$_v"
            ;;
        CHECK_INTERVAL)
            [ "$_v" -ge 10 ] || return 1
            CHECK_INTERVAL="$_v"
            ;;
        SKIP_IF_CHARGING)
            [ "$_v" -le 1 ] || return 1
            SKIP_IF_CHARGING="$_v"
            ;;
        ENABLE_NOTIFICATIONS)
            [ "$_v" -le 1 ] || return 1
            ENABLE_NOTIFICATIONS="$_v"
            ;;
        PROGRESS_NOTIFICATIONS)
            [ "$_v" -le 1 ] || return 1
            PROGRESS_NOTIFICATIONS="$_v"
            ;;
        KEEP_AWAKE)
            [ "$_v" -le 1 ] || return 1
            KEEP_AWAKE="$_v"
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

load_config() {
    reset_config_defaults
    [ -f "$CONFIG_FILE" ] || return 0
    while IFS='=' read -r _raw_k _raw_v || [ -n "$_raw_k" ]; do
        case "$_raw_k" in
            ""|\#*) continue ;;
        esac
        _k="${_raw_k%%#*}"
        case "$_k" in
            *[!A-Za-z0-9_]*) _k=$(printf '%s' "$_k" | tr -d ' \t\r') ;;
        esac
        [ -z "$_k" ] && continue
        _v="${_raw_v%%#*}"
        case "$_v" in
            *[!0-9]*) _v=$(printf '%s' "$_v" | tr -d ' \t\r"') ;;
        esac
        apply_config_pair "$_k" "$_v" >/dev/null 2>&1 || true
    done < "$CONFIG_FILE"
}

save_config() {
    mkdir -p "$CONFIG_DIR" 2>/dev/null || return 1
    _tmp="${CONFIG_FILE}.tmp.$$"
    cat > "$_tmp" << EOF
# Auto-Shutdown Daemon (ASDS) Persistent Configuration
# Stored outside the module directory so upgrades preserve your settings.

# Inactivity seconds with screen off before warning (min: 60, default: 9000 = 2.5h)
INACTIVITY_TIMEOUT=$INACTIVITY_TIMEOUT

# Warning countdown seconds on wake before shutdown (min: 10, default: 60)
WARN_TIME=$WARN_TIME

# Snooze duration in seconds (min: 60, default: 1200 = 20m)
SNOOZE_TIME=$SNOOZE_TIME

# Polling interval in seconds while monitoring (min: 10, default: 900 = 15m)
CHECK_INTERVAL=$CHECK_INTERVAL

# Pause timer while device is charging (0 = off, 1 = on)
SKIP_IF_CHARGING=$SKIP_IF_CHARGING

# Enable Android status-bar notifications via shell UID 2000 (1 = on, 0 = off)
ENABLE_NOTIFICATIONS=$ENABLE_NOTIFICATIONS

# Post periodic remaining-time updates on poll ticks (1 = on, 0 = quiet)
PROGRESS_NOTIFICATIONS=$PROGRESS_NOTIFICATIONS

# Wake on time during deep sleep (1 = one-shot RTC wakealarm with wakelock fallback, 0 = off)
KEEP_AWAKE=$KEEP_AWAKE
EOF
    chmod 644 "$_tmp" 2>/dev/null || true
    mv -f "$_tmp" "$CONFIG_FILE"
}

set_config_values() {
    load_config
    if [ "$#" -lt 1 ]; then
        echo "[!] Usage: asds set <KEY> <VALUE> | asds set <KEY>=<VALUE> ..." >&2
        return 1
    fi

    case "$1" in
        *=*)
            for _pair in "$@"; do
                _k="${_pair%%=*}"
                _v="${_pair#*=}"
                if [ "$_k" = "$_pair" ] || ! apply_config_pair "$_k" "$_v"; then
                    echo "[!] Invalid setting or out-of-range value: $_pair" >&2
                    return 1
                fi
            done
            ;;
        *)
            if [ "$#" -ne 2 ]; then
                echo "[!] Usage: asds set <KEY> <VALUE>" >&2
                return 1
            fi
            if ! apply_config_pair "$1" "$2"; then
                echo "[!] Invalid setting or out-of-range value: $1=$2" >&2
                return 1
            fi
            ;;
    esac

    if ! save_config; then
        echo "[!] Failed to write config file: $CONFIG_FILE" >&2
        return 1
    fi
    echo "[+] Saved configuration to $CONFIG_FILE"
    _pid=$(get_daemon_pid)
    if [ -n "$_pid" ]; then
        touch "$RELOAD_FILE"
        kill -USR1 "$_pid" 2>/dev/null || true
        echo "[+] Signaled running daemon (PID: $_pid) to reload configuration."
    fi
    return 0
}

show_config() {
    load_config
    echo "=========================================="
    echo " ASDS CONFIGURATION ($CONFIG_FILE)"
    echo "=========================================="
    echo " INACTIVITY_TIMEOUT     = $INACTIVITY_TIMEOUT ($(( INACTIVITY_TIMEOUT / 60 )) min)"
    echo " WARN_TIME              = $WARN_TIME (${WARN_TIME}s)"
    echo " SNOOZE_TIME            = $SNOOZE_TIME ($(( SNOOZE_TIME / 60 )) min)"
    echo " CHECK_INTERVAL         = $CHECK_INTERVAL ($(( CHECK_INTERVAL / 60 )) min)"
    echo " SKIP_IF_CHARGING       = $SKIP_IF_CHARGING"
    echo " ENABLE_NOTIFICATIONS   = $ENABLE_NOTIFICATIONS"
    echo " PROGRESS_NOTIFICATIONS = $PROGRESS_NOTIFICATIONS"
    echo " KEEP_AWAKE             = $KEEP_AWAKE"
    echo "=========================================="
}

# --- BACKGROUND DAEMON ---

cleanup_daemon() {
    if [ -n "$SLEEP_PID" ]; then
        kill "$SLEEP_PID" 2>/dev/null || true
        wait "$SLEEP_PID" 2>/dev/null || true
        SLEEP_PID=""
    fi
    clear_rtc_wakealarm >/dev/null 2>&1 || true
    release_wakelock "$TIMER_WAKELOCK"
    release_wakelock "$WARN_WAKELOCK"
    rm -f "$PID_FILE" "$WARN_FILE"
    log_msg "Daemon stopped."
}

on_term_signal() {
    cleanup_daemon
    exit 0
}

on_wake_signal() {
    WAKE_PENDING=1
    if [ -n "$SLEEP_PID" ]; then
        kill "$SLEEP_PID" 2>/dev/null || true
    fi
}

sleep_interruptible() {
    _secs="$1"
    is_uint "$_secs" && [ "$_secs" -gt 0 ] || return 0
    if [ "$WAKE_PENDING" -eq 1 ] || [ -f "$STOP_FILE" ] || [ -f "$SNOOZE_FILE" ] || [ -f "$RELOAD_FILE" ]; then
        WAKE_PENDING=0
        return 0
    fi
    sleep "$_secs" &
    SLEEP_PID=$!
    if [ "$WAKE_PENDING" -eq 1 ] || [ -f "$STOP_FILE" ] || [ -f "$SNOOZE_FILE" ] || [ -f "$RELOAD_FILE" ]; then
        kill "$SLEEP_PID" 2>/dev/null || true
    fi
    wait "$SLEEP_PID" 2>/dev/null || true
    SLEEP_PID=""
    WAKE_PENDING=0
}

# Wait using hardware RTC interrupt (`rtcwake -m on`) when idle on battery so
# deep `mem` suspend cannot freeze CLOCK_MONOTONIC `sleep`. Falls back to
# sysfs wakealarm + sleep_interruptible if rtcwake or RTC device is unavailable.
sleep_rtc_or_interruptible() {
    _secs="$1"
    _use_rtc="${2:-0}"
    _arm_secs="${3:-$_secs}"
    is_uint "$_secs" && [ "$_secs" -gt 0 ] || return 0
    if [ "$WAKE_PENDING" -eq 1 ] || [ -f "$STOP_FILE" ] || [ -f "$SNOOZE_FILE" ] || [ -f "$RELOAD_FILE" ]; then
        WAKE_PENDING=0
        return 0
    fi

    if [ "$_use_rtc" -eq 1 ] && [ "$KEEP_AWAKE" -eq 1 ] && [ -n "$RTCWAKE_BIN" ] && [ -x "$RTCWAKE_BIN" ] && [ -e "$RTC_DEV" ]; then
        release_wakelock "$TIMER_WAKELOCK"
        "$RTCWAKE_BIN" -d "$RTC_DEV" -m on -s "$_secs" >/dev/null 2>&1 &
        SLEEP_PID=$!
        if [ "$WAKE_PENDING" -eq 1 ] || [ -f "$STOP_FILE" ] || [ -f "$SNOOZE_FILE" ] || [ -f "$RELOAD_FILE" ]; then
            kill "$SLEEP_PID" 2>/dev/null || true
        fi
        wait "$SLEEP_PID" 2>/dev/null
        _rtc_rc=$?
        SLEEP_PID=""
        if [ "$WAKE_PENDING" -eq 1 ] || [ -f "$STOP_FILE" ] || [ -f "$SNOOZE_FILE" ] || [ -f "$RELOAD_FILE" ]; then
            clear_rtc_wakealarm >/dev/null 2>&1 || true
            WAKE_PENDING=0
            return 0
        fi
        if [ "$_rtc_rc" -eq 0 ]; then
            # Hold a brief wakelock across the check loop so the kernel cannot
            # re-suspend before DEADLINE is checked and WARN_WAKELOCK is armed.
            acquire_wakelock "$TIMER_WAKELOCK"
            return 0
        fi
        log_msg "Warning: rtcwake failed (rc=$_rtc_rc); falling back to wakelock sleep."
        acquire_wakelock "$TIMER_WAKELOCK"
    elif [ "$_use_rtc" -eq 1 ]; then
        arm_idle_wake "$_arm_secs"
    fi

    sleep_interruptible "$_secs"
}

run_daemon() {
    mkdir -p "$RUN_DIR" 2>/dev/null
    # Prevent duplicate workers if already active (verify cmdline to avoid PID reuse)
    if [ -f "$PID_FILE" ]; then
        _existing=$(cat "$PID_FILE" 2>/dev/null)
        if is_daemon_pid "$_existing" && [ "$_existing" != "$$" ]; then
            exit 0
        fi
    fi

    load_config
    rm -f "$STOP_FILE" "$SNOOZE_FILE" "$RELOAD_FILE" "$WARN_FILE"

    SCREEN_OFF_AT=$(get_boottime_sec)
    DEADLINE=$(( SCREEN_OFF_AT + INACTIVITY_TIMEOUT ))
    write_atomic "$STATE_FILE" "$SCREEN_OFF_AT"
    write_atomic "$DEADLINE_FILE" "$DEADLINE"

    trap 'on_term_signal' INT TERM
    trap 'on_wake_signal' USR1 HUP

    echo "$$" > "$PID_FILE"

    log_msg "Shutdown daemon active (PID: $$, version: $ASDS_VERSION). Timeout: ${INACTIVITY_TIMEOUT}s, Poll: ${CHECK_INTERVAL}s."

    NOTIF_STARTUP_DONE=0
    NOTIF_STARTUP_RETRIES=0
    LAST_SEEN_ACT=$(get_last_user_activity)

    while true; do
        WAKE_PENDING=0
        # 1. External cancel / stop check
        if [ -f "$STOP_FILE" ]; then
            log_msg "Stop signal detected. Exiting daemon."
            send_notif "Auto-Shutdown Cancelled" "Inactivity timer has been manually stopped."
            rm -f "$STOP_FILE"
            cleanup_daemon
            exit 0
        fi

        # 2. Reload configuration cleanly if changed
        _prev_timeout="$INACTIVITY_TIMEOUT"
        load_config
        if [ -f "$RELOAD_FILE" ] || [ "$INACTIVITY_TIMEOUT" -ne "$_prev_timeout" ]; then
            rm -f "$RELOAD_FILE"
            if [ "$INACTIVITY_TIMEOUT" -ne "$_prev_timeout" ]; then
                _delta=$(( INACTIVITY_TIMEOUT - _prev_timeout ))
                DEADLINE=$(( DEADLINE + _delta ))
                write_atomic "$DEADLINE_FILE" "$DEADLINE"
            fi
            log_msg "Configuration reloaded (timeout=${INACTIVITY_TIMEOUT}s, warn=${WARN_TIME}s, snooze=${SNOOZE_TIME}s, poll=${CHECK_INTERVAL}s, skip_charging=${SKIP_IF_CHARGING})."
        fi

        # 3. External snooze check (adds SNOOZE_TIME to deadline or from now)
        if [ -f "$SNOOZE_FILE" ]; then
            rm -f "$SNOOZE_FILE" "$WARN_FILE"
            NOW=$(get_boottime_sec)
            if [ "$DEADLINE" -gt "$NOW" ]; then
                DEADLINE=$(( DEADLINE + SNOOZE_TIME ))
            else
                DEADLINE=$(( NOW + SNOOZE_TIME ))
            fi
            write_atomic "$DEADLINE_FILE" "$DEADLINE"
            _rem=$(( DEADLINE - NOW ))
            _rem_mins=$(( (_rem + 59) / 60 ))
            log_msg "Manual snooze applied (+${SNOOZE_TIME}s). Remaining: ${_rem}s."
            if is_notif_ready; then
                grant_notif_perms
                send_notif "Shutdown Snoozed" "Added $(( SNOOZE_TIME / 60 ))m. Next alert in approx ${_rem_mins}m." && NOTIF_STARTUP_DONE=1
            fi
            _sleep_for="$CHECK_INTERVAL"
            [ "$_rem" -lt "$_sleep_for" ] && _sleep_for="$_rem"
            sleep_rtc_or_interruptible "$_sleep_for" 1 "$_rem"
            continue
        fi

        NOW=$(get_boottime_sec)
        _state_title=""
        _state_body=""
        _sleep_for="$CHECK_INTERVAL"
        _use_rtc_sleep=0
        _arm_secs=0

        # 4. Charging bypass
        if [ "$SKIP_IF_CHARGING" -eq 1 ] && is_charging; then
            clear_rtc_wakealarm >/dev/null 2>&1 || true
            release_wakelock "$TIMER_WAKELOCK"
            SCREEN_OFF_AT="$NOW"
            DEADLINE=$(( NOW + INACTIVITY_TIMEOUT ))
            write_atomic "$STATE_FILE" "$SCREEN_OFF_AT"
            write_atomic "$DEADLINE_FILE" "$DEADLINE"
            LAST_SEEN_ACT=$(get_last_user_activity)
            _state_title="Auto-Shutdown Paused"
            _state_body="Device is charging. Timer suspended."
        # 5. Screen awake check (resets timer while in use)
        elif is_screen_on; then
            clear_rtc_wakealarm >/dev/null 2>&1 || true
            release_wakelock "$TIMER_WAKELOCK"
            SCREEN_OFF_AT="$NOW"
            DEADLINE=$(( NOW + INACTIVITY_TIMEOUT ))
            write_atomic "$STATE_FILE" "$SCREEN_OFF_AT"
            write_atomic "$DEADLINE_FILE" "$DEADLINE"
            LAST_SEEN_ACT=$(get_last_user_activity)
            _state_title="Auto-Shutdown Active"
            _state_body="Screen is ON. Timer resets until screen turns off."
            # Use rtcwake even while screen is ON so turning the screen off
            # mid-interval cannot freeze a CLOCK_MONOTONIC `sleep 900` in mem suspend.
            _use_rtc_sleep=1
            _arm_secs="$INACTIVITY_TIMEOUT"
        else
            # Check if user woke/interacted with device between polling intervals
            _curr_act=$(get_last_user_activity)
            if [ -n "$LAST_SEEN_ACT" ] && [ -n "$_curr_act" ] && uint_gt "$_curr_act" "$LAST_SEEN_ACT"; then
                LAST_SEEN_ACT="$_curr_act"
                SCREEN_OFF_AT="$NOW"
                DEADLINE=$(( NOW + INACTIVITY_TIMEOUT ))
                write_atomic "$STATE_FILE" "$SCREEN_OFF_AT"
                write_atomic "$DEADLINE_FILE" "$DEADLINE"
                log_msg "User activity detected between polls. Timer reset to ${INACTIVITY_TIMEOUT}s."
            elif [ -z "$LAST_SEEN_ACT" ] && [ -n "$_curr_act" ]; then
                LAST_SEEN_ACT="$_curr_act"
            fi

            # 6. Inactivity calculation while screen is OFF
            REMAINING_SECS=$(( DEADLINE - NOW ))

            if [ "$REMAINING_SECS" -gt 0 ]; then
                _use_rtc_sleep=1
                _arm_secs="$REMAINING_SECS"
                REMAINING_MINS=$(( (REMAINING_SECS + 59) / 60 ))
                _state_title="Auto-Shutdown Monitoring"
                _state_body="Device idle. Shutting down in approx ${REMAINING_MINS}m."
                if [ "$REMAINING_SECS" -lt "$_sleep_for" ]; then
                    _sleep_for="$REMAINING_SECS"
                fi
            else
                IDLE_DURATION=$(( NOW - SCREEN_OFF_AT ))
                log_msg "Inactivity limit reached (${IDLE_DURATION}s). Starting ${WARN_TIME}s warning."

                # Always hold a temporary wakelock during the short warning countdown
                # so deep sleep cannot stall the 60s countdown into hours.
                acquire_wakelock "$WARN_WAKELOCK"
                release_wakelock "$TIMER_WAKELOCK"

                # Wake screen to display warning
                input keyevent 224 >/dev/null 2>&1 || true

                if [ -f "$RELOAD_FILE" ]; then
                    rm -f "$RELOAD_FILE"
                    load_config
                fi
                WAKE_PENDING=0

                # Settle delay: allow wake transition to register before taking baseline
                sleep_interruptible 2

                [ -f "$STOP_FILE" ] && continue
                [ -f "$SNOOZE_FILE" ] && continue

                BASE_USER_ACT=$(get_last_user_activity)

                WARN_REMAINING="$WARN_TIME"
                ABORT_SHUTDOWN=0
                ABORT_REASON=""
                [ "$ENABLE_NOTIFICATIONS" -eq 1 ] && grant_notif_perms

                while [ "$WARN_REMAINING" -gt 0 ]; do
                    if [ -f "$RELOAD_FILE" ]; then
                        rm -f "$RELOAD_FILE"
                        load_config
                    fi
                    WAKE_PENDING=0

                    write_atomic "$WARN_FILE" "$WARN_REMAINING"
                    send_notif "SHUTDOWN IMMINENT" "Shutting down in ${WARN_REMAINING}s! Touch screen or unlock to cancel." || true

                    _step=5
                    [ "$WARN_REMAINING" -lt "$_step" ] && _step="$WARN_REMAINING"
                    sleep_interruptible "$_step"
                    WARN_REMAINING=$(( WARN_REMAINING - _step ))

                    if [ -f "$STOP_FILE" ]; then
                        log_msg "Stop file created during countdown. Aborting."
                        send_notif "Auto-Shutdown Cancelled" "Timer cancelled." || true
                        rm -f "$STOP_FILE"
                        cleanup_daemon
                        exit 0
                    fi

                    if [ -f "$SNOOZE_FILE" ]; then
                        rm -f "$SNOOZE_FILE"
                        ABORT_SHUTDOWN=1
                        ABORT_REASON="Manual snooze during warning"
                        break
                    fi

                    if [ "$SKIP_IF_CHARGING" -eq 1 ] && is_charging; then
                        ABORT_SHUTDOWN=1
                        ABORT_REASON="Charger connected during warning"
                        break
                    fi

                    CURRENT_USER_ACT=$(get_last_user_activity)
                    if [ -n "$BASE_USER_ACT" ] && [ -n "$CURRENT_USER_ACT" ]; then
                        if uint_gt "$CURRENT_USER_ACT" "$BASE_USER_ACT"; then
                            ABORT_SHUTDOWN=1
                            ABORT_REASON="Physical touch detected during warning"
                            break
                        fi
                    fi
                done

                rm -f "$WARN_FILE"
                release_wakelock "$WARN_WAKELOCK"

                if [ "$ABORT_SHUTDOWN" -eq 1 ]; then
                    NOW=$(get_boottime_sec)
                    DEADLINE=$(( NOW + SNOOZE_TIME ))
                    write_atomic "$DEADLINE_FILE" "$DEADLINE"
                    LAST_SEEN_ACT=$(get_last_user_activity)
                    log_msg "${ABORT_REASON}. Snoozing for ${SNOOZE_TIME}s."
                    send_notif "Shutdown Snoozed" "Activity detected. Snoozing for $(( SNOOZE_TIME / 60 )) minutes." && NOTIF_STARTUP_DONE=1
                    _sleep_for="$CHECK_INTERVAL"
                    [ "$SNOOZE_TIME" -lt "$_sleep_for" ] && _sleep_for="$SNOOZE_TIME"
                    sleep_rtc_or_interruptible "$_sleep_for" 1 "$SNOOZE_TIME"
                    continue
                else
                    acquire_wakelock "$WARN_WAKELOCK"
                    execute_shutdown
                    cleanup_daemon
                    exit 0
                fi
            fi
        fi

        # Dispatch startup / progress notification cleanly once Android NotificationManager & CE storage are ready
        if [ "$ENABLE_NOTIFICATIONS" -eq 1 ] && { [ "$NOTIF_STARTUP_DONE" -eq 0 ] || [ "$PROGRESS_NOTIFICATIONS" -eq 1 ]; }; then
            if is_notif_ready; then
                grant_notif_perms
                if send_notif "$_state_title" "$_state_body"; then
                    if [ "$NOTIF_STARTUP_DONE" -eq 0 ]; then
                        NOTIF_STARTUP_DONE=1
                        log_msg "Startup notification posted."
                    fi
                elif [ "$NOTIF_STARTUP_DONE" -eq 0 ] && [ "$NOTIF_STARTUP_RETRIES" -lt 6 ]; then
                    NOTIF_STARTUP_RETRIES=$(( NOTIF_STARTUP_RETRIES + 1 ))
                    [ "$_sleep_for" -gt 10 ] && _sleep_for=10
                elif [ "$NOTIF_STARTUP_DONE" -eq 0 ] && [ "$NOTIF_STARTUP_RETRIES" -eq 6 ]; then
                    NOTIF_STARTUP_RETRIES=7
                    log_msg "Warning: startup notification failed after retries; will keep monitoring."
                fi
            elif [ "$NOTIF_STARTUP_DONE" -eq 0 ] && [ "$NOTIF_STARTUP_RETRIES" -lt 6 ]; then
                NOTIF_STARTUP_RETRIES=$(( NOTIF_STARTUP_RETRIES + 1 ))
                [ "$_sleep_for" -gt 10 ] && _sleep_for=10
            elif [ "$NOTIF_STARTUP_DONE" -eq 0 ] && [ "$NOTIF_STARTUP_RETRIES" -eq 6 ]; then
                NOTIF_STARTUP_RETRIES=7
                log_msg "Notification service/CE storage still locked; continuing timer in background."
            fi
        fi

        sleep_rtc_or_interruptible "$_sleep_for" "$_use_rtc_sleep" "$_arm_secs"
    done
}

# --- CONTROL ACTIONS ---

start_daemon() {
    mkdir -p "$RUN_DIR" 2>/dev/null
    PID=$(get_daemon_pid)
    if [ -n "$PID" ]; then
        echo "[!] Daemon is ALREADY running (PID: $PID)."
        return 0
    fi
    rm -f "$STOP_FILE" "$WARN_FILE"
    if command -v setsid >/dev/null 2>&1; then
        setsid "$SH_BIN" "$0" --worker </dev/null >/dev/null 2>&1 &
    else
        "$SH_BIN" "$0" --worker </dev/null >/dev/null 2>&1 &
    fi
    _tries=0
    NEW_PID=""
    while [ "$_tries" -lt 20 ]; do
        NEW_PID=$(get_daemon_pid)
        [ -n "$NEW_PID" ] && break
        if sleep 0.1 2>/dev/null; then
            _tries=$(( _tries + 1 ))
        else
            sleep 1
            _tries=$(( _tries + 10 ))
        fi
    done
    if [ -n "$NEW_PID" ]; then
        echo "[+] Daemon started successfully (PID: $NEW_PID)."
        return 0
    fi
    echo "[-] Failed to start daemon. Check $LOG_FILE." >&2
    return 1
}

stop_daemon() {
    load_config
    PID=$(get_daemon_pid)
    if [ -z "$PID" ]; then
        echo "[!] Daemon is not running."
        rm -f "$PID_FILE" "$STOP_FILE" "$WARN_FILE"
        return 0
    fi
    echo "[*] Sending stop signal to PID $PID..."
    touch "$STOP_FILE"
    kill -TERM "$PID" 2>/dev/null || kill "$PID" 2>/dev/null
    _tries=0
    while kill -0 "$PID" 2>/dev/null; do
        if [ "$_tries" -ge 30 ]; then
            kill -KILL "$PID" 2>/dev/null || true
            break
        fi
        if sleep 0.1 2>/dev/null; then
            _tries=$(( _tries + 1 ))
        else
            sleep 1
            _tries=$(( _tries + 10 ))
        fi
    done
    rm -f "$PID_FILE" "$STOP_FILE" "$WARN_FILE"
    send_notif "Auto-Shutdown" "Daemon stopped via CLI."
    echo "[+] Daemon stopped."
    return 0
}

snooze_daemon() {
    load_config
    PID=$(get_daemon_pid)
    if [ -z "$PID" ]; then
        echo "[!] Cannot snooze: Daemon is not running." >&2
        return 1
    fi
    touch "$SNOOZE_FILE"
    kill -USR1 "$PID" 2>/dev/null || true
    echo "[+] Snooze signal sent (+$(( SNOOZE_TIME / 60 )) min) to daemon (PID: $PID)."
    return 0
}

collect_status_vars() {
    load_config
    ST_PID=$(get_daemon_pid)
    ST_RUNNING=0
    [ -n "$ST_PID" ] && ST_RUNNING=1

    ST_SCREEN_ON=0
    is_screen_on && ST_SCREEN_ON=1

    ST_CHARGING=0
    is_charging && ST_CHARGING=1

    ST_NOW=$(get_boottime_sec)
    ST_WARNING_ACTIVE=0
    ST_WARNING_SECS=0
    if [ -f "$WARN_FILE" ]; then
        _w=$(cat "$WARN_FILE" 2>/dev/null)
        if is_uint "$_w"; then
            ST_WARNING_ACTIVE=1
            ST_WARNING_SECS="$_w"
        fi
    fi

    ST_INACTIVE=0
    ST_REMAINING="$INACTIVITY_TIMEOUT"

    if [ "$ST_RUNNING" -eq 1 ]; then
        if [ "$SKIP_IF_CHARGING" -eq 1 ] && [ "$ST_CHARGING" -eq 1 ]; then
            ST_INACTIVE=0
            ST_REMAINING="$INACTIVITY_TIMEOUT"
        elif [ "$ST_SCREEN_ON" -eq 1 ] && [ "$ST_WARNING_ACTIVE" -eq 0 ]; then
            ST_INACTIVE=0
            ST_REMAINING="$INACTIVITY_TIMEOUT"
        else
            _off="$ST_NOW"
            if [ -f "$STATE_FILE" ]; then
                _s=$(cat "$STATE_FILE" 2>/dev/null)
                is_uint "$_s" && _off="$_s"
            fi
            ST_INACTIVE=$(( ST_NOW - _off ))
            [ "$ST_INACTIVE" -lt 0 ] && ST_INACTIVE=0

            if [ -f "$DEADLINE_FILE" ]; then
                _dl=$(cat "$DEADLINE_FILE" 2>/dev/null)
                if is_uint "$_dl"; then
                    ST_REMAINING=$(( _dl - ST_NOW ))
                else
                    ST_REMAINING=$(( INACTIVITY_TIMEOUT - ST_INACTIVE ))
                fi
            else
                ST_REMAINING=$(( INACTIVITY_TIMEOUT - ST_INACTIVE ))
            fi
            [ "$ST_REMAINING" -lt 0 ] && ST_REMAINING=0
        fi
    else
        ST_INACTIVE=0
        ST_REMAINING=0
    fi
}

show_status_json() {
    collect_status_vars
    _run_b="false"; [ "$ST_RUNNING" -eq 1 ] && _run_b="true"
    _scr_b="false"; [ "$ST_SCREEN_ON" -eq 1 ] && _scr_b="true"
    _chg_b="false"; [ "$ST_CHARGING" -eq 1 ] && _chg_b="true"
    _wrn_b="false"; [ "$ST_WARNING_ACTIVE" -eq 1 ] && _wrn_b="true"
    _pid_json="null"; [ -n "$ST_PID" ] && _pid_json="$ST_PID"
    _skip_b="false"; [ "$SKIP_IF_CHARGING" -eq 1 ] && _skip_b="true"
    _notif_b="false"; [ "$ENABLE_NOTIFICATIONS" -eq 1 ] && _notif_b="true"
    _prog_b="false"; [ "$PROGRESS_NOTIFICATIONS" -eq 1 ] && _prog_b="true"
    _awake_b="false"; [ "$KEEP_AWAKE" -eq 1 ] && _awake_b="true"

    cat << EOF
{
  "version": "$ASDS_VERSION",
  "running": $_run_b,
  "pid": $_pid_json,
  "screen_on": $_scr_b,
  "charging": $_chg_b,
  "warning_active": $_wrn_b,
  "warning_remaining_sec": $ST_WARNING_SECS,
  "inactive_sec": $ST_INACTIVE,
  "remaining_sec": $ST_REMAINING,
  "uptime_sec": $ST_NOW,
  "config": {
    "inactivity_timeout": $INACTIVITY_TIMEOUT,
    "warn_time": $WARN_TIME,
    "snooze_time": $SNOOZE_TIME,
    "check_interval": $CHECK_INTERVAL,
    "skip_if_charging": $_skip_b,
    "enable_notifications": $_notif_b,
    "progress_notifications": $_prog_b,
    "keep_awake": $_awake_b
  }
}
EOF
}

show_status() {
    if [ "$1" = "--json" ]; then
        show_status_json
        return 0
    fi
    collect_status_vars
    echo "=========================================="
    if [ "$ST_RUNNING" -eq 1 ]; then
        echo " Daemon Status: RUNNING (PID: $ST_PID)"
        if [ "$ST_WARNING_ACTIVE" -eq 1 ]; then
            echo " Screen State : WARNING COUNTDOWN (${ST_WARNING_SECS}s left)"
            echo " Inactive Time: $(( ST_INACTIVE / 60 )) min(s)"
            echo " Time to Alert: 0 min(s) (SHUTDOWN IMMINENT)"
        elif [ "$SKIP_IF_CHARGING" -eq 1 ] && [ "$ST_CHARGING" -eq 1 ]; then
            echo " Screen State : PAUSED (Device charging)"
            echo " Inactive Time: 0 min(s)"
            echo " Time to Alert: $(( INACTIVITY_TIMEOUT / 60 )) min(s)"
        elif [ "$ST_SCREEN_ON" -eq 1 ]; then
            echo " Screen State : AWAKE (Device in use - timer reset)"
            echo " Inactive Time: 0 min(s)"
            echo " Time to Alert: $(( INACTIVITY_TIMEOUT / 60 )) min(s)"
        else
            echo " Screen State : ASLEEP (Timer actively ticking)"
            echo " Inactive Time: $(( ST_INACTIVE / 60 )) min(s)"
            echo " Time to Alert: $(( ST_REMAINING / 60 )) min(s) ($ST_REMAINING seconds)"
        fi
        if [ "$ST_CHARGING" -eq 1 ]; then
            echo " Power State  : CHARGING"
        else
            echo " Power State  : ON BATTERY"
        fi
    else
        echo " Daemon Status: STOPPED"
    fi
    echo " Config       : Timeout=$(( INACTIVITY_TIMEOUT / 60 ))m | Warn=${WARN_TIME}s | Snooze=$(( SNOOZE_TIME / 60 ))m | SkipChg=$SKIP_IF_CHARGING | KeepAwake=$KEEP_AWAKE"
    echo "=========================================="
}

show_log() {
    _lines="${1:-20}"
    is_uint "$_lines" || _lines=20
    if [ -f "$LOG_FILE" ]; then
        tail -n "$_lines" "$LOG_FILE"
    else
        echo "[No logs yet]"
    fi
}

clear_log() {
    : > "$LOG_FILE" 2>/dev/null || rm -f "$LOG_FILE"
    echo "[+] Log cleared."
}

# --- INTERACTIVE CLI MENU ---

configure_menu() {
    while true; do
        echo ""
        show_config
        echo " 1) Set Inactivity Timeout (minutes)"
        echo " 2) Set Warning Countdown (seconds)"
        echo " 3) Set Snooze Duration (minutes)"
        echo " 4) Set Polling Interval (minutes)"
        echo " 5) Toggle Skip While Charging"
        echo " 6) Toggle Status Notifications"
        echo " 7) Toggle Progress Poll Notifications"
        echo " 8) Toggle Exact Timer Wakelock (KEEP_AWAKE)"
        echo " 0) Back to Main Menu"
        echo "=========================================="
        printf "Select an option [0-8]: "
        read -r _c
        case "$_c" in
            1)
                printf "Enter inactivity timeout in minutes (>= 1): "
                read -r _mins
                if is_uint "$_mins" && [ "$_mins" -ge 1 ]; then
                    set_config_values INACTIVITY_TIMEOUT "$(( _mins * 60 ))"
                else
                    echo "[!] Invalid minutes."
                fi
                ;;
            2)
                printf "Enter warning duration in seconds (>= 10): "
                read -r _secs
                set_config_values WARN_TIME "$_secs"
                ;;
            3)
                printf "Enter snooze duration in minutes (>= 1): "
                read -r _mins
                if is_uint "$_mins" && [ "$_mins" -ge 1 ]; then
                    set_config_values SNOOZE_TIME "$(( _mins * 60 ))"
                else
                    echo "[!] Invalid minutes."
                fi
                ;;
            4)
                printf "Enter check interval in minutes (>= 1): "
                read -r _mins
                if is_uint "$_mins" && [ "$_mins" -ge 1 ]; then
                    set_config_values CHECK_INTERVAL "$(( _mins * 60 ))"
                else
                    echo "[!] Invalid minutes."
                fi
                ;;
            5)
                load_config
                if [ "$SKIP_IF_CHARGING" -eq 1 ]; then
                    set_config_values SKIP_IF_CHARGING 0
                else
                    set_config_values SKIP_IF_CHARGING 1
                fi
                ;;
            6)
                load_config
                if [ "$ENABLE_NOTIFICATIONS" -eq 1 ]; then
                    set_config_values ENABLE_NOTIFICATIONS 0
                else
                    set_config_values ENABLE_NOTIFICATIONS 1
                fi
                ;;
            7)
                load_config
                if [ "$PROGRESS_NOTIFICATIONS" -eq 1 ]; then
                    set_config_values PROGRESS_NOTIFICATIONS 0
                else
                    set_config_values PROGRESS_NOTIFICATIONS 1
                fi
                ;;
            8)
                load_config
                if [ "$KEEP_AWAKE" -eq 1 ]; then
                    set_config_values KEEP_AWAKE 0
                else
                    set_config_values KEEP_AWAKE 1
                fi
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                echo "Invalid option."
                ;;
        esac
    done
}

interactive_menu() {
    while true; do
        load_config
        echo ""
        echo "=========================================="
        echo "       AUTO-SHUTDOWN CONTROL MENU (ASDS)  "
        echo "=========================================="
        show_status
        echo " 1) Check Status & Remaining Time"
        echo " 2) Snooze Shutdown ($(( SNOOZE_TIME / 60 )) mins)"
        echo " 3) Stop / Cancel Daemon"
        echo " 4) Start / Restart Daemon"
        echo " 5) View Live Log (Last 20 lines)"
        echo " 6) SHUTDOWN NOW (Immediate Power Off)"
        echo " 7) Configure Settings"
        echo " 0) Exit Menu"
        echo "=========================================="
        printf "Select an option [0-7]: "
        read -r choice
        case "$choice" in
            1)
                ;;
            2)
                snooze_daemon
                ;;
            3)
                stop_daemon
                ;;
            4)
                stop_daemon
                start_daemon
                ;;
            5)
                echo "--- Last 20 Log Entries ---"
                show_log 20
                echo "---------------------------"
                ;;
            6)
                printf "Are you sure you want to turn off the device? (y/n): "
                read -r confirm
                case "$confirm" in
                    y*|Y*)
                        echo "[*] Shutting down device now..."
                        execute_shutdown
                        exit 0
                        ;;
                    *)
                        echo "[-] Shutdown aborted."
                        ;;
                esac
                ;;
            7)
                configure_menu
                ;;
            0|q|Q)
                echo "Exiting menu. Daemon remains running in background."
                exit 0
                ;;
            *)
                echo "Invalid option. Enter 0 to 7."
                ;;
        esac
        printf "\nPress [ENTER] to continue..."
        read -r _
    done
}

show_help() {
    cat << EOF
Auto-Shutdown Daemon & Controller (ASDS) $ASDS_VERSION

Usage: asds [command] [args]

Commands:
  menu                  Open interactive CLI control menu (default in TTY)
  start                 Start background daemon if not running
  stop                  Stop daemon cleanly
  restart               Restart daemon
  toggle                Toggle daemon running state (start/stop)
  reload                Signal running daemon to reload configuration
  status [--json]       Show daemon status and remaining time
  snooze                Extend current shutdown deadline by SNOOZE_TIME
  log [lines]           Show recent log entries (default: 20)
  clear-log             Truncate the log file
  config                Display active configuration
  set <KEY> <VALUE>     Update persistent config key(s) and reload daemon
  help                  Show this help message
EOF
}

# --- ROUTER & ENTRY POINT ---

case "$1" in
    --worker)
        run_daemon
        ;;
    start)
        start_daemon
        ;;
    stop)
        stop_daemon
        ;;
    restart)
        stop_daemon
        start_daemon
        ;;
    toggle)
        _pid=$(get_daemon_pid)
        if [ -n "$_pid" ]; then
            stop_daemon
        else
            start_daemon
        fi
        ;;
    reload)
        _pid=$(get_daemon_pid)
        if [ -n "$_pid" ]; then
            touch "$RELOAD_FILE"
            kill -USR1 "$_pid" 2>/dev/null || true
            echo "[+] Reload signal sent to daemon (PID: $_pid)."
        else
            echo "[!] Daemon is not running." >&2
            exit 1
        fi
        ;;
    status)
        show_status "$2"
        ;;
    snooze)
        snooze_daemon
        ;;
    log)
        show_log "$2"
        ;;
    clear-log)
        clear_log
        ;;
    config)
        show_config
        ;;
    set)
        shift
        set_config_values "$@"
        ;;
    menu)
        interactive_menu
        ;;
    help|-h|--help)
        show_help
        ;;
    "")
        if [ -t 0 ]; then
            interactive_menu
        else
            if [ "$(getprop sys.boot_completed)" = "1" ]; then
                start_daemon
            else
                (
                    while [ "$(getprop sys.boot_completed)" != "1" ]; do
                        sleep 2
                    done
                    start_daemon
                ) </dev/null >/dev/null 2>&1 &
            fi
        fi
        ;;
    *)
        echo "[!] Unknown command: $1" >&2
        show_help >&2
        exit 1
        ;;
esac

exit $?
