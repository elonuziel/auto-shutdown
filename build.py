#!/usr/bin/env python3
"""Build a clean, flashable KernelSU / APatch / Magisk module ZIP archive."""

from __future__ import annotations

import argparse
from pathlib import Path
import sys
import zipfile

ROOT = Path(__file__).resolve().parent

MODULE_FILES: list[tuple[str, int]] = [
    ("module.prop", 0o644),
    ("customize.sh", 0o755),
    ("service.sh", 0o755),
    ("action.sh", 0o755),
    ("uninstall.sh", 0o755),
    ("auto_shutdown.sh", 0o755),
    ("system/bin/asds", 0o755),
]

WEBROOT_DIR = "webroot"
TEXT_EXTENSIONS = {".sh", ".prop", ".html", ".css", ".js"}
FIXED_DATE_TIME = (2026, 1, 1, 0, 0, 0)


def read_module_version() -> str:
    prop_file = ROOT / "module.prop"
    for line in prop_file.read_text(encoding="utf-8").splitlines():
        if line.startswith("version="):
            return line.split("=", 1)[1].strip()
    return "unknown"


def make_dir_info(rel_dir: str, mode: int = 0o755) -> zipfile.ZipInfo:
    arcname = rel_dir.rstrip("/") + "/"
    info = zipfile.ZipInfo(arcname, date_time=FIXED_DATE_TIME)
    info.create_system = 3  # Unix
    info.external_attr = ((0o040000 | mode) << 16) | 0x10
    return info


def make_file_info(rel_path: str, mode: int) -> zipfile.ZipInfo:
    info = zipfile.ZipInfo(rel_path, date_time=FIXED_DATE_TIME)
    info.create_system = 3  # Unix
    info.compress_type = zipfile.ZIP_DEFLATED
    info.external_attr = (0o100000 | mode) << 16
    return info


def read_normalized_bytes(path: Path) -> bytes:
    raw = path.read_bytes()
    if path.suffix in TEXT_EXTENSIONS or path.name in {"asds", "module.prop"}:
        return raw.replace(b"\r\n", b"\n")
    return raw


def build_zip(output_path: Path) -> None:
    files_to_pack: list[tuple[str, int]] = list(MODULE_FILES)

    webroot_path = ROOT / WEBROOT_DIR
    if webroot_path.is_dir():
        for child in sorted(webroot_path.rglob("*")):
            if child.is_file():
                rel = child.relative_to(ROOT).as_posix()
                files_to_pack.append((rel, 0o644))

    for rel, _ in files_to_pack:
        if not (ROOT / rel).is_file():
            raise FileNotFoundError(f"Missing required module file: {rel}")

    dirs_added: set[str] = set()
    output_path.parent.mkdir(parents=True, exist_ok=True)

    with zipfile.ZipFile(output_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for rel, mode in files_to_pack:
            parts = Path(rel).parts[:-1]
            for i in range(1, len(parts) + 1):
                dir_rel = "/".join(parts[:i])
                if dir_rel not in dirs_added:
                    zf.writestr(make_dir_info(dir_rel), b"")
                    dirs_added.add(dir_rel)

            data = read_normalized_bytes(ROOT / rel)
            zf.writestr(make_file_info(rel, mode), data)

    with zipfile.ZipFile(output_path, "r") as zf:
        bad = zf.testzip()
        if bad is not None:
            raise RuntimeError(f"Corrupted entry in ZIP: {bad}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Build flashable ASDS KernelSU module ZIP.")
    parser.add_argument(
        "-o",
        "--output",
        default=str(ROOT / "asds-module.zip"),
        help="Output ZIP path (default: ./asds-module.zip)",
    )
    parser.add_argument(
        "--versioned",
        action="store_true",
        help="Name output as asds-module-<version>.zip in repo root",
    )
    args = parser.parse_args()

    out = Path(args.output)
    if args.versioned:
        out = ROOT / f"asds-module-{read_module_version()}.zip"

    build_zip(out)
    size_kb = out.stat().st_size / 1024.0
    print(f"[+] Built {out} ({size_kb:.1f} KiB, version {read_module_version()})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
