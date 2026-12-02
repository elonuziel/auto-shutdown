#!/system/bin/sh
# =============================================================================
# KernelSU / APatch / Magisk Action Button Hook (action.sh)
# Tapping "Action" in the manager toggles the daemon on or off.
# =============================================================================

unset ASH_STANDALONE
export PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"

case "$0" in
    */*) MODDIR="${0%/*}" ;;
    *)   MODDIR="/data/adb/modules/auto_shutdown" ;;
esac

SCRIPT="$MODDIR/auto_shutdown.sh"
if [ ! -f "$SCRIPT" ]; then
    echo "[!] Error: $SCRIPT not found." >&2
    exit 1
fi

SH_BIN="${ASDS_SH:-/system/bin/sh}"
[ -x "$SH_BIN" ] || SH_BIN="$(command -v sh)"

echo "=========================================="
echo "  Auto-Shutdown Daemon (ASDS) - Action    "
echo "=========================================="

"$SH_BIN" "$SCRIPT" toggle
echo ""
"$SH_BIN" "$SCRIPT" status
echo ""
echo "Tip: Open WebUI in KernelSU Manager or run 'asds' as root for snooze & settings."

exit 0
