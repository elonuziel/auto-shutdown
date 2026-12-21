#!/system/bin/sh
# =============================================================================
# AUTO-SHUTDOWN DAEMON (ASDS) - DIRECT INSTALLER
# Installs directly as a KernelSU / BakaSU / APatch / Magisk module when
# /data/adb/modules exists, or falls back to /data/adb/service.d (--service-d).
# =============================================================================

if [ "$(id -u)" -ne 0 ]; then
    echo "[!] Error: Root privileges required. Run as 'su'." >&2
    exit 1
fi

case "$0" in
    */*) SRC_DIR="${0%/*}" ;;
    *)   SRC_DIR="." ;;
esac

if [ ! -f "$SRC_DIR/auto_shutdown.sh" ]; then
    echo "[!] Error: auto_shutdown.sh not found in $SRC_DIR" >&2
    exit 1
fi

MODE="auto"
case "$1" in
    --module)    MODE="module" ;;
    --service-d) MODE="service_d" ;;
    "")          ;;
    *)
        echo "Usage: sh $0 [--module|--service-d]" >&2
        exit 1
        ;;
esac

if [ "$MODE" = "auto" ]; then
    if [ -d "/data/adb/modules" ] && [ -f "$SRC_DIR/module.prop" ]; then
        MODE="module"
    else
        MODE="service_d"
    fi
fi

install_cli_wrapper() {
    _bindir="$1"
    _script="$2"
    mkdir -p "$_bindir" 2>/dev/null || return 0
    cat > "$_bindir/asds" << EOF
#!/system/bin/sh
unset ASH_STANDALONE
exec /system/bin/sh "$_script" "\$@"
EOF
    chmod 755 "$_bindir/asds"
    chown 0:0 "$_bindir/asds" 2>/dev/null || true
    echo "[+] Installed 'asds' CLI command at $_bindir/asds"
}

init_persistent_config() {
    _cfg_dir="/data/adb/auto_shutdown"
    _cfg_file="$_cfg_dir/config.sh"
    mkdir -p "$_cfg_dir"
    if [ ! -f "$_cfg_file" ]; then
        cat > "$_cfg_file" << 'EOF'
# Auto-Shutdown Daemon (ASDS) Persistent Configuration
INACTIVITY_TIMEOUT=9000
WARN_TIME=60
SNOOZE_TIME=1200
CHECK_INTERVAL=900
SKIP_IF_CHARGING=0
ENABLE_NOTIFICATIONS=1
PROGRESS_NOTIFICATIONS=1
KEEP_AWAKE=1
EOF
        chmod 644 "$_cfg_file"
        echo "[+] Created default config at $_cfg_file"
    else
        echo "[+] Preserved existing config at $_cfg_file"
    fi
}

strip_cr() {
    for _f in "$@"; do
        [ -f "$_f" ] || continue
        sed -i 's/\r$//' "$_f" 2>/dev/null || {
            tr -d '\r' < "$_f" > "${_f}.tmp" && mv -f "${_f}.tmp" "$_f"
        }
    done
}

echo ""
echo "=========================================="
echo "  Installing Auto-Shutdown Daemon (ASDS)  "
echo "=========================================="

init_persistent_config

if [ "$MODE" = "module" ]; then
    MOD_DIR="/data/adb/modules/auto_shutdown"
    mkdir -p "$MOD_DIR/webroot"
    # Clean any stale system/ folder from older installs to avoid metamodule prompts
    rm -rf "$MOD_DIR/system"

    cp -f "$SRC_DIR/module.prop" "$MOD_DIR/module.prop"
    cp -f "$SRC_DIR/customize.sh" "$MOD_DIR/customize.sh"
    cp -f "$SRC_DIR/service.sh" "$MOD_DIR/service.sh"
    cp -f "$SRC_DIR/action.sh" "$MOD_DIR/action.sh"
    cp -f "$SRC_DIR/uninstall.sh" "$MOD_DIR/uninstall.sh"
    cp -f "$SRC_DIR/auto_shutdown.sh" "$MOD_DIR/auto_shutdown.sh"

    if [ -d "$SRC_DIR/webroot" ]; then
        cp -rf "$SRC_DIR/webroot/." "$MOD_DIR/webroot/"
    fi

    strip_cr \
        "$MOD_DIR/module.prop" \
        "$MOD_DIR/customize.sh" \
        "$MOD_DIR/service.sh" \
        "$MOD_DIR/action.sh" \
        "$MOD_DIR/uninstall.sh" \
        "$MOD_DIR/auto_shutdown.sh"

    chmod 755 "$MOD_DIR" "$MOD_DIR/webroot"
    chmod 644 "$MOD_DIR/module.prop"
    chmod 755 "$MOD_DIR/customize.sh" "$MOD_DIR/service.sh" "$MOD_DIR/action.sh" \
              "$MOD_DIR/uninstall.sh" "$MOD_DIR/auto_shutdown.sh"
    [ -d "$MOD_DIR/webroot" ] && chmod 644 "$MOD_DIR/webroot"/* 2>/dev/null || true
    chown -R 0:0 "$MOD_DIR" 2>/dev/null || true

    for _legacy in /data/adb/service.d/auto_shutdown.sh /data/adb/service.d/asds.sh; do
        if [ -f "$_legacy" ] && grep -qiE "auto-shutdown|shutdown_timer" "$_legacy" 2>/dev/null; then
            /system/bin/sh "$_legacy" stop >/dev/null 2>&1 || true
            rm -f "$_legacy"
            echo "[+] Removed legacy $_legacy"
        fi
    done

    if [ -d "/data/adb/ksu" ]; then
        install_cli_wrapper "/data/adb/ksu/bin" "$MOD_DIR/auto_shutdown.sh"
    fi
    if [ -d "/data/adb/ap" ]; then
        install_cli_wrapper "/data/adb/ap/bin" "$MOD_DIR/auto_shutdown.sh"
    fi
    if [ -d "/data/adb/magisk" ] && [ ! -d "/data/adb/ksu" ] && [ ! -d "/data/adb/ap" ]; then
        install_cli_wrapper "$MOD_DIR/system/bin" "$MOD_DIR/auto_shutdown.sh"
    fi

    echo "[+] Installed module to $MOD_DIR"
    /system/bin/sh "$MOD_DIR/auto_shutdown.sh" restart
else
    TARGET_DIR="/data/adb/service.d"
    TARGET_SCRIPT="$TARGET_DIR/auto_shutdown.sh"
    mkdir -p "$TARGET_DIR"
    cp -f "$SRC_DIR/auto_shutdown.sh" "$TARGET_SCRIPT"
    strip_cr "$TARGET_SCRIPT"
    chmod 755 "$TARGET_SCRIPT"
    chown 0:0 "$TARGET_SCRIPT" 2>/dev/null || true
    echo "[+] Installed service script to $TARGET_SCRIPT"

    install_cli_wrapper "/data/adb/ksu/bin" "$TARGET_SCRIPT"
    ln -sf "$TARGET_SCRIPT" /data/local/tmp/asds 2>/dev/null || true

    /system/bin/sh "$TARGET_SCRIPT" restart
fi

echo ""
echo "Installation Complete!"
echo "Type 'asds' in any root terminal to open the controller menu."
echo ""
