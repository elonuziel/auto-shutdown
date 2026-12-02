#!/system/bin/sh
# =============================================================================
# KernelSU / APatch / Magisk Late-Start Service (service.sh)
# =============================================================================

unset ASH_STANDALONE
export PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"

case "$0" in
    */*) MODDIR="${0%/*}" ;;
    *)   MODDIR="/data/adb/modules/auto_shutdown" ;;
esac

# Wait until Android framework finishes booting
while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 2
done

# Allow NotificationManager and PowerManager services to finish settling
sleep 3

SH_BIN="${ASDS_SH:-/system/bin/sh}"
[ -x "$SH_BIN" ] || SH_BIN="$(command -v sh)"

# Launch the background auto-shutdown daemon cleanly
"$SH_BIN" "$MODDIR/auto_shutdown.sh" start >/dev/null 2>&1
