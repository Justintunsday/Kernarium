#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Unit tests for tools/aot/list_candidates.py."""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import pathlib
import sys
import tempfile
import unittest
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tools" / "aot"))

import fixture  # noqa: E402
import list_candidates  # noqa: E402


class ListCandidatesTest(unittest.TestCase):
    def test_scan_roots_classifies_system_app_units_and_apk_libs(self):
        with tempfile.TemporaryDirectory() as scratch:
            base = pathlib.Path(scratch)
            sys_root = base / "system"
            prod_root = base / "product"

            elf_bytes = fixture.build()
            oat_bytes = fixture.build_oat(code=True)
            # Appending trailing padding preserves ELF headers/sections while giving a distinct SHA-256.
            elf_bytes_2 = elf_bytes + b"\x00" * 16

            covered_lib = sys_root / "system" / "lib64" / "libcovered.so"
            covered_lib.parent.mkdir(parents=True)
            covered_lib.write_bytes(elf_bytes)

            new_sys_lib = sys_root / "system" / "lib64" / "libnew.so"
            new_sys_lib.write_bytes(elf_bytes_2)

            app_odex = prod_root / "priv-app" / "SystemUI" / "oat" / "arm64" / "SystemUI.odex"
            app_odex.parent.mkdir(parents=True)
            app_odex.write_bytes(oat_bytes)

            apk_path = prod_root / "app" / "WebView" / "WebView.apk"
            apk_path.parent.mkdir(parents=True)
            with zipfile.ZipFile(apk_path, "w", compression=zipfile.ZIP_STORED) as zf:
                zf.writestr("lib/arm64-v8a/libwebviewchromium.so", b"\x7fELF" + b"\x00" * 128)

            candidates, embedded = list_candidates.scan_roots(
                {"system": sys_root, "product": prod_root},
                covered_paths={"/system/lib64/libcovered.so"},
                covered_sha256s=set(),
            )
            paths = {c.guest_path: c for c in candidates}
            self.assertNotIn("/system/lib64/libcovered.so", paths)
            self.assertIn("/system/lib64/libnew.so", paths)
            self.assertFalse(paths["/system/lib64/libnew.so"].readonly_app_unit_ok)
            self.assertTrue(paths["/system/lib64/libnew.so"].rewritable)

            self.assertIn("/product/priv-app/SystemUI/oat/arm64/SystemUI.odex", paths)
            self.assertTrue(paths["/product/priv-app/SystemUI/oat/arm64/SystemUI.odex"].readonly_app_unit_ok)
            self.assertTrue(paths["/product/priv-app/SystemUI/oat/arm64/SystemUI.odex"].rewritable)

            self.assertEqual(len(embedded), 1)
            self.assertEqual(embedded[0].apk_guest_path, "/product/app/WebView/WebView.apk")
            self.assertEqual(embedded[0].entry_name, "lib/arm64-v8a/libwebviewchromium.so")
            self.assertFalse(embedded[0].compressed)


if __name__ == "__main__":
    unittest.main(verbosity=2)
