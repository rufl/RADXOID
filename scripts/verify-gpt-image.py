#!/usr/bin/env python3
"""Verify that a RADXOID ROCK 3A gpt.img is bootable from microSD/eMMC."""

from __future__ import annotations

import struct
import sys
from pathlib import Path

SECTOR_SIZE = 512
IDBLOADER_LBA = 64
IDBLOADER_MAGIC = b"RKNS"
FIT_MAGIC = b"\xd0\x0d\xfe\xed"
ANDROID_BOOT_MAGIC = b"ANDROID!"
DTBO_MAGIC = b"\xd7\xb7\xab\x1e"
SPARSE_MAGIC = b"\x3a\xff\x26\xed"
LP_GEOMETRY_MAGIC = b"\x67\x44\x6c\x61"  # 0x616c4467 LE at super+4096

REQUIRED_PARTITIONS = (
    "uboot",
    "misc",
    "dtbo",
    "vbmeta",
    "boot",
    "recovery",
    "metadata",
    "super",
    "userdata",
)


def parse_gpt(fp):
    fp.seek(SECTOR_SIZE)
    hdr = fp.read(92)
    if len(hdr) < 92 or hdr[:8] != b"EFI PART":
        return None, ["Missing or invalid primary GPT header (expected 'EFI PART' at LBA 1)"]

    part_lba = struct.unpack("<Q", hdr[72:80])[0]
    num_parts = struct.unpack("<I", hdr[80:84])[0]
    ent_size = struct.unpack("<I", hdr[84:88])[0]
    if ent_size < 128 or num_parts == 0 or num_parts > 1024:
        return None, [f"Invalid GPT partition entry metadata (count={num_parts}, size={ent_size})"]

    fp.seek(part_lba * SECTOR_SIZE)
    parts = {}
    for _ in range(num_parts):
        ent = fp.read(ent_size)
        if len(ent) < 128:
            break
        if ent[:16] == b"\x00" * 16:
            continue
        first_lba = struct.unpack("<Q", ent[32:40])[0]
        last_lba = struct.unpack("<Q", ent[40:48])[0]
        name = ent[56:128].decode("utf-16le", errors="replace").rstrip("\x00")
        parts[name] = {
            "name": name,
            "first_lba": first_lba,
            "last_lba": last_lba,
            "sectors": (last_lba - first_lba + 1) if last_lba >= first_lba else 0,
            "bytes": ((last_lba - first_lba + 1) * SECTOR_SIZE) if last_lba >= first_lba else 0,
        }
    return parts, []


def verify_gpt_image(gpt_path: Path, check_siblings: bool = True) -> list[str]:
    errors: list[str] = []
    if not gpt_path.is_file():
        return [f"GPT image not found: {gpt_path}"]

    size = gpt_path.stat().st_size
    if size < (IDBLOADER_LBA + 1) * SECTOR_SIZE:
        return [f"GPT image too small ({size} bytes): {gpt_path}"]

    with gpt_path.open("rb") as fp:
        parts, gpt_errors = parse_gpt(fp)
        errors.extend(gpt_errors)
        if parts is None:
            return errors

        # 1. idbloader at LBA 64
        fp.seek(IDBLOADER_LBA * SECTOR_SIZE)
        idb_head = fp.read(4)
        if idb_head != IDBLOADER_MAGIC:
            errors.append(
                f"LBA {IDBLOADER_LBA} missing Rockchip idbloader magic RKNS (got {idb_head.hex()})"
            )

        # 2. Required partitions
        for req in REQUIRED_PARTITIONS:
            if req not in parts:
                errors.append(f"Missing required GPT partition: '{req}'")

        # 3. uboot partition content & size
        if "uboot" in parts:
            uboot = parts["uboot"]
            fp.seek(uboot["first_lba"] * SECTOR_SIZE)
            uboot_head = fp.read(4)
            if uboot_head != FIT_MAGIC:
                errors.append(
                    f"'uboot' partition at LBA {uboot['first_lba']} does not contain a FIT image "
                    f"(expected {FIT_MAGIC.hex()}, got {uboot_head.hex()})"
                )
            if check_siblings:
                uboot_img = gpt_path.parent / "uboot.img"
                if uboot_img.is_file() and uboot_img.stat().st_size > uboot["bytes"]:
                    errors.append(
                        f"uboot.img ({uboot_img.stat().st_size} B) exceeds GPT 'uboot' partition "
                        f"({uboot['bytes']} B)"
                    )

        # 4. boot partition magic
        if "boot" in parts:
            boot = parts["boot"]
            fp.seek(boot["first_lba"] * SECTOR_SIZE)
            boot_head = fp.read(8)
            if boot_head != ANDROID_BOOT_MAGIC:
                errors.append(
                    f"'boot' partition at LBA {boot['first_lba']} missing ANDROID! header "
                    f"(got {boot_head.hex()})"
                )

        # 5. dtbo partition: must target SD/eMMC, not PCIe/NVMe
        if "dtbo" in parts:
            dtbo = parts["dtbo"]
            fp.seek(dtbo["first_lba"] * SECTOR_SIZE)
            dtbo_blob = fp.read(min(dtbo["bytes"], 65536))
            if dtbo_blob[:4] != DTBO_MAGIC:
                errors.append(
                    f"'dtbo' partition at LBA {dtbo['first_lba']} missing DTBO header "
                    f"(expected {DTBO_MAGIC.hex()}, got {dtbo_blob[:4].hex()})"
                )
            if b"3c0800000.pcie" in dtbo_blob:
                errors.append(
                    "'dtbo' partition sets androidboot.boot_devices to PCIe/NVMe (3c0800000.pcie); "
                    "BOARD_USES_SPI_NVME_BOOT must be false for SD/eMMC boot"
                )
            if b"fe2b0000.dwmmc" not in dtbo_blob:
                errors.append(
                    "'dtbo' partition does not include microSD boot device 'fe2b0000.dwmmc'"
                )

        # 6. super partition: must be raw unsparsed liblp, never Android sparse
        if "super" in parts:
            sup = parts["super"]
            fp.seek(sup["first_lba"] * SECTOR_SIZE)
            sup_head = fp.read(4)
            if sup_head == SPARSE_MAGIC:
                errors.append(
                    "'super' partition contains a raw Android sparse image (3aff26ed) instead of "
                    "unsparsed raw data; ensure 'file' and 'simg2img' are installed when running android-gpt.sh"
                )
            else:
                fp.seek(sup["first_lba"] * SECTOR_SIZE + 4096)
                lp_magic = fp.read(4)
                if lp_magic != LP_GEOMETRY_MAGIC:
                    errors.append(
                        f"'super' partition at +4096 missing Android liblp geometry magic "
                        f"(expected {LP_GEOMETRY_MAGIC.hex()}, got {lp_magic.hex()})"
                    )

        # 7. userdata partition sanity
        if "userdata" in parts and parts["userdata"]["sectors"] == 0:
            errors.append("'userdata' partition has 0 sectors")

    # 8. Optional sibling parameter.txt check
    if check_siblings:
        param = gpt_path.parent / "parameter.txt"
        if param.is_file():
            param_text = param.read_text(encoding="utf-8", errors="replace")
            if "(uboot)" not in param_text:
                errors.append(f"Sibling {param.name} does not declare a (uboot) partition")

    return errors


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print("Usage: verify-gpt-image.py <path/to/gpt.img> [--no-siblings]", file=sys.stderr)
        return 2

    gpt_path = Path(argv[1])
    check_siblings = "--no-siblings" not in argv[2:]
    errors = verify_gpt_image(gpt_path, check_siblings=check_siblings)
    if errors:
        print(f"GPT bootability check FAILED for {gpt_path}:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(f"GPT bootability check OK: {gpt_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
