#!/bin/sh
# Build a flashable KernelSU / APatch / Magisk module ZIP archive.

set -e

case "$0" in
    */*) SCRIPT_DIR="${0%/*}" ;;
    *)   SCRIPT_DIR="." ;;
esac

cd "$SCRIPT_DIR"

OUT="${1:-asds-module.zip}"

if command -v python3 >/dev/null 2>&1; then
    exec python3 ./build.py -o "$OUT"
elif command -v python >/dev/null 2>&1; then
    exec python ./build.py -o "$OUT"
fi

if ! command -v zip >/dev/null 2>&1; then
    echo "[!] Neither python3 nor zip found in PATH." >&2
    exit 1
fi

rm -f "$OUT"
zip -r -9 "$OUT" \
    module.prop \
    customize.sh \
    service.sh \
    action.sh \
    uninstall.sh \
    auto_shutdown.sh \
    system \
    webroot

echo "[+] Built $OUT"
