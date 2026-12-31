#!/system/bin/sh
# =============================================================================
# KernelSU / APatch / Magisk Uninstall Hook (uninstall.sh)
# Stops running daemon and cleans up runtime & configuration files.
# =============================================================================

unset ASH_STANDALONE
export PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"

PID_FILE="/data/local/tmp/shutdown_timer.pid"

if [ -f "$PID_FILE" ]; then
    PID=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
        _is_asds=1
        if [ -r "/proc/$PID/cmdline" ]; then
            _cmd=$(tr '\0' ' ' < "/proc/$PID/cmdline" 2>/dev/null || true)
            case "$_cmd" in
                *auto_shutdown*) _is_asds=1 ;;
                *) _is_asds=0 ;;
            esac
        fi
        if [ "$_is_asds" -eq 1 ]; then
            touch /data/local/tmp/stop_shutdown_timer
            kill -TERM "$PID" 2>/dev/null || kill "$PID" 2>/dev/null
            sleep 1
            kill -0 "$PID" 2>/dev/null && kill -KILL "$PID" 2>/dev/null || true
        fi
    fi
fi

# Clear any RTC wakealarm and release wakelocks held by the daemon
if [ -w /sys/class/rtc/rtc0/wakealarm ]; then
    printf '0\n' > /sys/class/rtc/rtc0/wakealarm 2>/dev/null || true
fi
if [ -w /sys/power/wake_unlock ]; then
    printf '%s\n' "asds_timer" > /sys/power/wake_unlock 2>/dev/null || true
    printf '%s\n' "asds_warning" > /sys/power/wake_unlock 2>/dev/null || true
fi

# Clean up KernelSU / APatch wrappers if they belong to this module
for _bin in /data/adb/ksu/bin/asds /data/adb/ap/bin/asds /data/local/tmp/asds; do
    if [ -L "$_bin" ] || grep -q "auto_shutdown" "$_bin" 2>/dev/null; then
        rm -f "$_bin"
    fi
done

# Clean up runtime state and persistent config
rm -f /data/local/tmp/shutdown_timer.pid \
      /data/local/tmp/stop_shutdown_timer \
      /data/local/tmp/snooze_shutdown_timer \
      /data/local/tmp/reload_shutdown_timer \
      /data/local/tmp/shutdown_last_active \
      /data/local/tmp/shutdown_deadline \
      /data/local/tmp/shutdown_warning \
      /data/local/tmp/shutdown_log.txt \
      /data/local/tmp/*.tmp.*

rm -rf /data/adb/auto_shutdown
