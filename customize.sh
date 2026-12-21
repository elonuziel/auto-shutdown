#!/system/bin/sh
# =============================================================================
# KernelSU / BakaSU / APatch / Magisk Installer Hook (customize.sh)
# Sourced by the module installer inside $MODPATH.
# =============================================================================

SKIPUNZIP=0

ui_print "************************************************"
ui_print "   Auto-Shutdown Daemon (ASDS) v2.3.0           "
if [ "$KSU" = "true" ]; then
    ui_print "   Environment: KernelSU / BakaSU (${KSU_VER:-ok})"
elif [ "$APATCH" = "true" ]; then
    ui_print "   Environment: APatch (${APATCH_VER:-ok})"
elif [ -n "$MAGISK_VER" ]; then
    ui_print "   Environment: Magisk ($MAGISK_VER)"
else
    ui_print "   Environment: Generic Root Module"
fi
ui_print "************************************************"

# 1. Initialize persistent config outside $MODPATH so upgrades keep user settings
CONFIG_DIR="/data/adb/auto_shutdown"
CONFIG_FILE="$CONFIG_DIR/config.sh"
mkdir -p "$CONFIG_DIR"

if [ ! -f "$CONFIG_FILE" ]; then
    ui_print "- Creating default configuration at $CONFIG_FILE"
    cat > "$CONFIG_FILE" << 'EOF'
# Auto-Shutdown Daemon (ASDS) Persistent Configuration
# Stored outside the module directory so upgrades preserve your settings.

# Inactivity seconds with screen off before warning (min: 60, default: 9000 = 2.5h)
INACTIVITY_TIMEOUT=9000

# Warning countdown seconds on wake before shutdown (min: 10, default: 60)
WARN_TIME=60

# Snooze duration in seconds (min: 60, default: 1200 = 20m)
SNOOZE_TIME=1200

# Polling interval in seconds while monitoring (min: 10, default: 900 = 15m)
CHECK_INTERVAL=900

# Pause timer while device is charging (0 = off, 1 = on)
SKIP_IF_CHARGING=0

# Enable Android status-bar notifications via shell UID 2000 (1 = on, 0 = off)
ENABLE_NOTIFICATIONS=1

# Post periodic remaining-time updates on poll ticks (1 = on, 0 = quiet)
PROGRESS_NOTIFICATIONS=1

# Hold a partial wakelock while idle so deep sleep does not freeze the timer (1 = on, 0 = off)
KEEP_AWAKE=1
EOF
    chmod 644 "$CONFIG_FILE"
else
    ui_print "- Preserving existing configuration at $CONFIG_FILE"
fi

# 2. Clean up legacy service.d / manual installations to prevent duplicate daemons
for _legacy in /data/adb/service.d/auto_shutdown.sh /data/adb/service.d/asds.sh; do
    if [ -f "$_legacy" ] && grep -qiE "auto-shutdown|shutdown_timer" "$_legacy" 2>/dev/null; then
        ui_print "- Removing legacy $_legacy"
        /system/bin/sh "$_legacy" stop >/dev/null 2>&1 || true
        rm -f "$_legacy"
    fi
done

if [ -L "/data/local/tmp/asds" ]; then
    rm -f /data/local/tmp/asds
fi

# 3. Set explicit permissions (NOTE: never modify $MODPATH/webroot permissions!)
ui_print "- Setting module script permissions"
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/auto_shutdown.sh" 0 0 0755

# 4. Install 'asds' CLI wrapper without triggering KernelSU/BakaSU metamodule prompts
write_asds_wrapper() {
    _target="$1"
    rm -f "$_target"
    cat > "$_target" << 'EOF'
#!/system/bin/sh
unset ASH_STANDALONE
export PATH="/system/bin:/system/xbin:/vendor/bin:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:$PATH"
if [ -f "/data/adb/modules/auto_shutdown/auto_shutdown.sh" ]; then
    SCRIPT="/data/adb/modules/auto_shutdown/auto_shutdown.sh"
elif [ -f "/data/adb/modules_update/auto_shutdown/auto_shutdown.sh" ]; then
    SCRIPT="/data/adb/modules_update/auto_shutdown/auto_shutdown.sh"
else
    echo "[!] Error: auto_shutdown.sh not found." >&2
    exit 1
fi
exec /system/bin/sh "$SCRIPT" "$@"
EOF
    chmod 755 "$_target"
    chown 0:0 "$_target" 2>/dev/null || true
    ui_print "- Installed CLI command at $_target"
}

INSTALLED_CLI=0
if [ "$KSU" = "true" ] || [ -d "/data/adb/ksu" ]; then
    mkdir -p "/data/adb/ksu/bin"
    write_asds_wrapper "/data/adb/ksu/bin/asds"
    INSTALLED_CLI=1
fi

if [ "$APATCH" = "true" ] || [ -d "/data/adb/ap" ]; then
    mkdir -p "/data/adb/ap/bin"
    write_asds_wrapper "/data/adb/ap/bin/asds"
    INSTALLED_CLI=1
fi

# Only create $MODPATH/system/bin/asds on Magisk (not KernelSU/APatch, to avoid metamodule prompts)
if [ -n "$MAGISK_VER" ] && [ "$KSU" != "true" ] && [ "$APATCH" != "true" ]; then
    mkdir -p "$MODPATH/system/bin"
    write_asds_wrapper "$MODPATH/system/bin/asds"
    set_perm_recursive "$MODPATH/system" 0 2000 0755 0755
    INSTALLED_CLI=1
fi

if [ "$INSTALLED_CLI" -eq 0 ]; then
    mkdir -p "/data/local/tmp"
    write_asds_wrapper "/data/local/tmp/asds"
fi

ui_print "************************************************"
ui_print "  Installation complete!                        "
ui_print "  - Reboot to auto-start daemon at boot.        "
ui_print "  - Or tap WebUI / Action in Manager, or run    "
ui_print "    'asds' in a root shell.                     "
ui_print "************************************************"
