"""Unit tests for ROCK 3A GPT bootability verification and safe debloat rules."""

import importlib.util
import re
import struct
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
VERIFY_SCRIPT = ROOT / "scripts" / "verify-gpt-image.py"
DEBLOAT_SCRIPT = ROOT / "scripts" / "debloat.sh"

spec = importlib.util.spec_from_file_location("verify_gpt_image", VERIFY_SCRIPT)
verify_gpt_image = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(verify_gpt_image)

SECTOR = 512


def _make_synthetic_gpt(
    path: Path,
    *,
    include_uboot: bool = True,
    idb_magic: bytes = b"RKNS",
    uboot_magic: bytes = b"\xd0\x0d\xfe\xed",
    dtbo_payload: bytes = b"\xd7\xb7\xab\x1eandroidboot.boot_devices=fe310000.sdhci,fe2b0000.dwmmc\x00",
    boot_magic: bytes = b"ANDROID!",
    sparse_super: bool = False,
    lp_magic: bytes = b"\x67\x44\x6c\x61",
) -> None:
    """Create a compact synthetic GPT image exercising all validator checks."""
    part_names = ["security"]
    if include_uboot:
        part_names.append("uboot")
    part_names.extend(
        ["misc", "dtbo", "vbmeta", "boot", "recovery", "metadata", "super", "userdata"]
    )

    # Place partitions starting at LBA 100 (16 sectors = 8 KiB each, enough for super+4096)
    entries = []
    cur = 100
    for name in part_names:
        length = 16
        entries.append((name, cur, cur + length - 1))
        cur += length

    total_sectors = cur + 40
    buf = bytearray(total_sectors * SECTOR)

    # Primary GPT header at LBA 1
    hdr = bytearray(92)
    hdr[0:8] = b"EFI PART"
    struct.pack_into("<Q", hdr, 72, 2)  # partition entry array starts at LBA 2
    struct.pack_into("<I", hdr, 80, len(entries))
    struct.pack_into("<I", hdr, 84, 128)
    buf[SECTOR : SECTOR + 92] = hdr

    # Partition entries starting at LBA 2
    for idx, (name, first_lba, last_lba) in enumerate(entries):
        ent = bytearray(128)
        ent[0:16] = b"\x11" * 16  # non-zero type GUID
        struct.pack_into("<Q", ent, 32, first_lba)
        struct.pack_into("<Q", ent, 40, last_lba)
        encoded = name.encode("utf-16le")
        ent[56 : 56 + len(encoded)] = encoded
        off = 2 * SECTOR + idx * 128
        buf[off : off + 128] = ent

    # LBA 64 idbloader magic
    buf[64 * SECTOR : 64 * SECTOR + len(idb_magic)] = idb_magic

    # Populate partition contents
    by_name = {n: (s, e) for n, s, e in entries}
    if "uboot" in by_name:
        off = by_name["uboot"][0] * SECTOR
        buf[off : off + len(uboot_magic)] = uboot_magic
    if "dtbo" in by_name:
        off = by_name["dtbo"][0] * SECTOR
        buf[off : off + len(dtbo_payload)] = dtbo_payload
    if "boot" in by_name:
        off = by_name["boot"][0] * SECTOR
        buf[off : off + len(boot_magic)] = boot_magic
    if "super" in by_name:
        off = by_name["super"][0] * SECTOR
        if sparse_super:
            buf[off : off + 4] = b"\x3a\xff\x26\xed"
        else:
            buf[off + 4096 : off + 4096 + len(lp_magic)] = lp_magic

    path.write_bytes(buf)


class GptValidationTests(unittest.TestCase):
    def test_valid_sd_bootable_gpt_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            gpt = Path(tmp) / "gpt.img"
            _make_synthetic_gpt(gpt)
            (Path(tmp) / "uboot.img").write_bytes(b"\xd0\x0d\xfe\xed" + b"\x00" * 1020)
            (Path(tmp) / "parameter.txt").write_text("CMDLINE:mtdparts=rk29xxnand:0x2000@0x4000(uboot)\n")
            errors = verify_gpt_image.verify_gpt_image(gpt)
            self.assertEqual(errors, [])

    def test_rejects_missing_uboot_partition(self):
        with tempfile.TemporaryDirectory() as tmp:
            gpt = Path(tmp) / "gpt.img"
            _make_synthetic_gpt(gpt, include_uboot=False)
            errors = verify_gpt_image.verify_gpt_image(gpt)
            self.assertTrue(any("uboot" in e for e in errors), errors)

    def test_rejects_sparse_super_partition(self):
        with tempfile.TemporaryDirectory() as tmp:
            gpt = Path(tmp) / "gpt.img"
            _make_synthetic_gpt(gpt, sparse_super=True)
            errors = verify_gpt_image.verify_gpt_image(gpt)
            self.assertTrue(any("sparse" in e.lower() for e in errors), errors)

    def test_rejects_pcie_dtbo_boot_device(self):
        with tempfile.TemporaryDirectory() as tmp:
            gpt = Path(tmp) / "gpt.img"
            _make_synthetic_gpt(
                gpt,
                dtbo_payload=b"\xd7\xb7\xab\x1eandroidboot.boot_devices=3c0800000.pcie\x00",
            )
            errors = verify_gpt_image.verify_gpt_image(gpt)
            self.assertTrue(any("3c0800000.pcie" in e for e in errors), errors)

    def test_rejects_missing_idbloader_magic(self):
        with tempfile.TemporaryDirectory() as tmp:
            gpt = Path(tmp) / "gpt.img"
            _make_synthetic_gpt(gpt, idb_magic=b"\x00\x00\x00\x00")
            errors = verify_gpt_image.verify_gpt_image(gpt)
            self.assertTrue(any("RKNS" in e for e in errors), errors)

    def test_rejects_oversized_sibling_uboot_img(self):
        with tempfile.TemporaryDirectory() as tmp:
            gpt = Path(tmp) / "gpt.img"
            _make_synthetic_gpt(gpt)
            (Path(tmp) / "uboot.img").write_bytes(b"\x00" * (16 * SECTOR + 512))
            errors = verify_gpt_image.verify_gpt_image(gpt)
            self.assertTrue(any("exceeds GPT 'uboot' partition" in e for e in errors), errors)


class DebloatSafetyTests(unittest.TestCase):
    def test_debloat_preserves_boot_critical_packages_and_valid_make_syntax(self):
        text = DEBLOAT_SCRIPT.read_text(encoding="utf-8")
        match = re.search(
            r"# RADXOID_LEAN_DEBLOAT_BEGIN\n(.*?)# RADXOID_LEAN_DEBLOAT_END",
            text,
            re.S,
        )
        self.assertIsNotNone(match)
        block = match.group(1)

        # Ensure no '#' comment lines sit inside $(filter-out ...)
        filter_match = re.search(r"\$\(filter-out(.*?), \$\(PRODUCT_PACKAGES\)\)", block, re.S)
        self.assertIsNotNone(filter_match)
        self.assertNotIn("#", filter_match.group(1))

        critical = [
            "SystemUI",
            "Settings",
            "Launcher3QuickStep",
            "PermissionController",
            "NetworkStack",
            "Shell",
            "Keyguard",
            "StorageManager",
            "ContactsProvider",
        ]
        bloat = ["GmsCore", "Phonesky", "TeleService", "TvSettings", "PrintSpooler"]
        mk_content = (
            f"PRODUCT_PACKAGES := {' '.join(critical + bloat)}\n"
            f"{block}\n"
            "all:\n\t@echo $(PRODUCT_PACKAGES)\n"
        )
        with tempfile.NamedTemporaryFile("w", suffix=".mk", delete=False) as tf:
            tf.write(mk_content)
            mk_path = tf.name
        try:
            proc = subprocess.run(
                ["make", "-s", "-f", mk_path],
                capture_output=True,
                text=True,
                check=True,
            )
            remaining = proc.stdout.strip().split()
            for pkg in critical:
                self.assertIn(pkg, remaining, f"Boot-critical package removed: {pkg}")
            for pkg in bloat:
                self.assertNotIn(pkg, remaining, f"Expected bloat package not removed: {pkg}")
        finally:
            Path(mk_path).unlink(missing_ok=True)


if __name__ == "__main__":
    unittest.main()
