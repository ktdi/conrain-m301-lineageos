#!/usr/bin/env python3
"""Patch a stock Conrain M301 boot.bin for LineageOS 20 / Android 13.

Usage:
    patch-boot.py <stock_boot.bin> <output_boot.img>

The stock Android 9 boot image cannot mount /vendor under Android 13
first_stage_mount while the embedded DTB still requests dm-verity 1.0
(`wait,verify`). This script:

  1. Replaces the single ``wait,verify\\0`` DTB string with ``wait,nofail\\0``.
  2. Replaces ``veritykeyid=<id>`` in the 512-byte boot header cmdline
     (bytes 64:576) with ``androidboot.selinux=permissive``.
  3. Asserts the rewritten cmdline is shorter than 512 bytes and
     null-pads the cmdline field.
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

BOOT_MAGIC = b"ANDROID!"
CMDLINE_START = 64
CMDLINE_END = 576
CMDLINE_SIZE = CMDLINE_END - CMDLINE_START  # 512
BOOT_PARTITION_LIMIT = 16777216  # bytes

DTB_OLD = b"wait,verify\x00"
DTB_NEW = b"wait,nofail\x00"
SELINUX_ARG = "androidboot.selinux=permissive"
VERITY_RE = re.compile(rb"veritykeyid=\S+")


def die(message: str, code: int = 1) -> None:
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(code)


def patch_dtb(data: bytearray) -> None:
    count = data.count(DTB_OLD)
    already = data.count(DTB_NEW)
    if count == 1:
        data[:] = data.replace(DTB_OLD, DTB_NEW, 1)
        print("DTB: replaced wait,verify with wait,nofail")
        return
    if count == 0 and already == 1:
        print("DTB: wait,nofail already present; leaving DTB unchanged")
        return
    die(
        f"expected exactly one {DTB_OLD!r} in the embedded DTB, "
        f"found {count} (wait,nofail count={already})"
    )


def patch_cmdline(data: bytearray) -> None:
    field = bytes(data[CMDLINE_START:CMDLINE_END])
    cmdline = field.split(b"\x00", 1)[0]
    try:
        text = cmdline.decode("ascii")
    except UnicodeDecodeError as exc:
        die(f"boot cmdline is not ASCII: {exc}")

    print(f"cmdline before: {text}")

    if VERITY_RE.search(cmdline):
        new_text = VERITY_RE.sub(SELINUX_ARG.encode("ascii"), cmdline).decode("ascii")
    elif SELINUX_ARG in text and b"veritykeyid=" not in cmdline:
        new_text = text
        print("cmdline: veritykeyid already replaced")
    else:
        die("boot cmdline does not contain veritykeyid=<id>")

    new_text = " ".join(new_text.split())
    encoded = new_text.encode("ascii")
    if len(encoded) >= CMDLINE_SIZE:
        die(
            f"patched cmdline is {len(encoded)} bytes; "
            f"must be < {CMDLINE_SIZE}"
        )

    padded = encoded + b"\x00" * (CMDLINE_SIZE - len(encoded))
    data[CMDLINE_START:CMDLINE_END] = padded
    print(f"cmdline after:  {new_text}")


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Patch a stock Conrain M301 boot.bin so Android 13 can mount "
            "the stock Android 9 vendor partition."
        )
    )
    parser.add_argument("stock_boot", type=Path, help="stock boot.bin dump")
    parser.add_argument("output_boot", type=Path, help="patched boot image path")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    stock = args.stock_boot
    output = args.output_boot

    if not stock.is_file():
        die(f"stock boot image not found: {stock}")

    data = bytearray(stock.read_bytes())
    if len(data) < CMDLINE_END:
        die(f"{stock} is too small to be an Android boot image")
    if data[:8] != BOOT_MAGIC:
        die(f"{stock} is missing ANDROID! boot magic")

    patch_dtb(data)
    patch_cmdline(data)

    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_bytes(data)

    size = output.stat().st_size
    print(f"wrote {output} ({size} bytes)")
    if size > BOOT_PARTITION_LIMIT:
        die(
            f"patched boot image is {size} bytes; "
            f"M301 boot partition limit is {BOOT_PARTITION_LIMIT} bytes"
        )
    print(
        f"boot partition headroom: {BOOT_PARTITION_LIMIT - size} bytes "
        f"(limit {BOOT_PARTITION_LIMIT})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
