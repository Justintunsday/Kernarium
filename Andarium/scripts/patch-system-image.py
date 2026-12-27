#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Apply and verify surgical fast-scroll and swap-fault tuning on andarium-system.

Modifies only:
  1. boot/kernel-command-line.txt: appends `sysctl.vm.page-cluster=0` so random
     zswap/zram swap-in faults decompress 1 page (4 KiB) instead of 8 (32 KiB).
  2. guest/system.img -> vendor:/build.prop (single exclusive 4 KiB EROFS zstd
     block patched in-place at exact original uncompressed byte length):
       - ro.surface_flinger.max_frame_buffer_acquired_buffers=3
       - ro.surface_flinger.supports_background_blur=0
       - ro.surface_flinger.enable_layer_caching=true
       - ro.surface_flinger.use_context_priority=true
       - dalvik.vm.dex2oat-threads=2
       - dalvik.vm.background-dex2oat-threads=1
  3. guest/system.img -> system_ext:/etc/build.prop (single ASCII byte patched
     in-place in an uncompressed inline EROFS inode):
       - service.sf.prime_shader_cache=1

Preserves exact system.img byte size, GPT headers/entries, release-manifest.json,
partition-layout.json, every ELF binary, every SELinux xattr, every inode, and
100% of UmlArm64Aot.framework per-page code hashes and existing userdata disks.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

EROFS_SUPER_MAGIC_V1 = 0xE0F5E1E2
EROFS_INODE_FLAT_PLAIN = 0
EROFS_INODE_FLAT_COMPRESSION_LEGACY = 1
EROFS_INODE_FLAT_INLINE = 2
EROFS_INODE_FLAT_COMPRESSION = 3
EROFS_ZSTD_ALG_ID = 3
EROFS_FEATURE_INCOMPAT_ZERO_PADDING = 0x1

CMDLINE_ADDITION = "sysctl.vm.page-cluster=0"

VENDOR_PROP_REPLACEMENTS = (
    (
        "ro.surface_flinger.supports_background_blur=1",
        "ro.surface_flinger.supports_background_blur=0",
    ),
)

VENDOR_PROP_ADDITIONS = (
    "ro.surface_flinger.max_frame_buffer_acquired_buffers=3",
    "ro.surface_flinger.enable_layer_caching=true",
    "ro.surface_flinger.use_context_priority=true",
    "dalvik.vm.dex2oat-threads=2",
    "dalvik.vm.background-dex2oat-threads=1",
)

SYSTEM_EXT_PROP_OLD = b"service.sf.prime_shader_cache=0\n"
SYSTEM_EXT_PROP_NEW = b"service.sf.prime_shader_cache=1\n"


def _zstd_compress_level15(data: bytes) -> bytes:
    """Compress `data` into a single-segment, no-checksum zstd frame (fhd=0x60)."""
    try:
        from compression import zstd as std_zstd  # Python 3.14+

        out = std_zstd.compress(data, level=15)
        _verify_zstd_frame(out, data)
        return out
    except ImportError:
        pass

    try:
        import zstandard  # type: ignore[import-not-found]

        compressor = zstandard.ZstdCompressor(
            level=15, write_content_size=True, write_checksum=False
        )
        out = compressor.compress(data)
        _verify_zstd_frame(out, data)
        return out
    except ImportError:
        pass

    zstd_bin = shutil.which("zstd")
    if not zstd_bin:
        raise RuntimeError(
            "zstd compression requires Python 3.14+, the zstandard package, or the zstd CLI"
        )
    with tempfile.TemporaryDirectory(prefix="andarium-zstd-") as tmp:
        src = Path(tmp) / "in.bin"
        dst = Path(tmp) / "out.zst"
        src.write_bytes(data)
        subprocess.run(
            [zstd_bin, "-q", "-15", "--no-check", "--force", str(src), "-o", str(dst)],
            check=True,
        )
        out = dst.read_bytes()
    _verify_zstd_frame(out, data)
    return out


def _zstd_decompress(frame: bytes) -> bytes:
    try:
        from compression import zstd as std_zstd  # Python 3.14+

        return std_zstd.decompress(frame)
    except ImportError:
        pass

    try:
        import zstandard  # type: ignore[import-not-found]

        return zstandard.ZstdDecompressor().decompress(frame)
    except ImportError:
        pass

    zstd_bin = shutil.which("zstd")
    if not zstd_bin:
        raise RuntimeError(
            "zstd decompression requires Python 3.14+, the zstandard package, or the zstd CLI"
        )
    proc = subprocess.run(
        [zstd_bin, "-d", "-q", "-c"],
        input=frame,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
    )
    return proc.stdout


def _verify_zstd_frame(frame: bytes, expected_plain: bytes) -> None:
    if len(frame) < 8 or frame[:4] != b"\x28\xb5\x2f\xfd":
        raise RuntimeError("zstd output does not begin with a zstd frame magic")
    fhd = frame[4]
    single_seg = (fhd >> 5) & 1
    checksum_flag = (fhd >> 2) & 1
    if single_seg != 1 or checksum_flag != 0:
        raise RuntimeError(
            f"unexpected zstd frame header 0x{fhd:02x} (expected single_seg=1, checksum=0)"
        )
    if _zstd_decompress(frame) != expected_plain:
        raise RuntimeError("zstd round-trip decompression mismatch")


class ErofsPartition:
    """Minimal read-only EROFS reader for inspecting and locating exact blocks."""

    def __init__(self, stream, base_offset: int, size_bytes: int) -> None:
        self.stream = stream
        self.base = base_offset
        self.size = size_bytes
        sb = self._pread(1024, 128)
        (
            self.magic,
            self.checksum,
            self.feature_compat,
            self.blkszbits,
            self.sb_extslots,
            self.root_nid,
            self.inos,
            self.build_time,
            self.build_time_nsec,
            self.blocks,
            self.meta_blkaddr,
            self.xattr_blkaddr,
        ) = struct.unpack_from("<IIIBBHQQIIII", sb, 0)
        if self.magic != EROFS_SUPER_MAGIC_V1:
            raise RuntimeError(f"invalid EROFS magic 0x{self.magic:08x}")
        self.blksz = 1 << self.blkszbits
        if self.blksz != 4096:
            raise RuntimeError(f"unexpected EROFS block size {self.blksz}")
        self.feature_incompat, self.compr_algs = struct.unpack_from("<IH", sb, 80)

    def _pread(self, rel_offset: int, length: int) -> bytes:
        if rel_offset < 0 or rel_offset + length > self.size:
            raise RuntimeError(
                f"EROFS read out of bounds: offset={rel_offset} len={length} size={self.size}"
            )
        self.stream.seek(self.base + rel_offset)
        data = self.stream.read(length)
        if len(data) != length:
            raise RuntimeError(f"short EROFS read: got {len(data)}, want {length}")
        return data

    def _nid_off(self, nid: int) -> int:
        return self.meta_blkaddr * self.blksz + nid * 32

    def read_inode(self, nid: int) -> dict:
        off = self._nid_off(nid)
        head = self._pread(off, 64)
        i_format, i_xattr_icount = struct.unpack_from("<HH", head, 0)
        version = i_format & 1
        layout = (i_format >> 1) & 7
        if version == 0:
            i_mode, i_nlink, i_size, _, i_u, i_ino, i_uid, i_gid, _ = struct.unpack_from(
                "<HHIIIIHHI", head, 4
            )
            hdr_len = 32
        else:
            i_mode = struct.unpack_from("<H", head, 4)[0]
            i_size = struct.unpack_from("<Q", head, 8)[0]
            i_u = struct.unpack_from("<I", head, 16)[0]
            i_ino = struct.unpack_from("<I", head, 20)[0]
            i_uid, i_gid = struct.unpack_from("<II", head, 24)
            i_nlink = struct.unpack_from("<I", head, 44)[0]
            hdr_len = 64

        xattr_len = 12 + (i_xattr_icount - 1) * 4 if i_xattr_icount else 0
        return {
            "nid": nid,
            "off": off,
            "version": version,
            "layout": layout,
            "mode": i_mode,
            "size": i_size,
            "u": i_u,
            "ino": i_ino,
            "uid": i_uid,
            "gid": i_gid,
            "nlink": i_nlink,
            "tail_off": off + hdr_len + xattr_len,
        }

    def list_dir(self, nid: int) -> list[tuple[str, int, int]]:
        inode = self.read_inode(nid)
        data = self.read_plain_or_inline(inode)
        entries: list[tuple[str, int, int]] = []
        off = 0
        while off < len(data):
            blk = data[off : off + self.blksz]
            if len(blk) < 12:
                break
            first_nameoff = struct.unpack_from("<H", blk, 8)[0]
            count = first_nameoff // 12
            for i in range(count):
                e_nid, e_nameoff, e_ftype = struct.unpack_from("<QHB", blk, i * 12)
                next_nameoff = (
                    struct.unpack_from("<H", blk, (i + 1) * 12 + 8)[0]
                    if i + 1 < count
                    else len(blk)
                )
                raw_name = blk[e_nameoff:next_nameoff].split(b"\x00", 1)[0]
                entries.append((raw_name.decode("utf-8", "replace"), e_nid, e_ftype))
            off += self.blksz
        return entries

    def read_plain_or_inline(self, inode: dict) -> bytes:
        size = inode["size"]
        if size == 0:
            return b""
        layout = inode["layout"]
        if layout == EROFS_INODE_FLAT_PLAIN:
            return self._pread(inode["u"] * self.blksz, size)
        if layout == EROFS_INODE_FLAT_INLINE:
            full = size // self.blksz
            tail = size % self.blksz
            out = bytearray()
            if full:
                out.extend(self._pread(inode["u"] * self.blksz, full * self.blksz))
            if tail:
                out.extend(self._pread(inode["tail_off"], tail))
            return bytes(out)
        raise RuntimeError(f"expected plain/inline inode, got layout={layout}")

    def find(self, target_path: str) -> dict:
        parts = [p for p in target_path.strip("/").split("/") if p]
        nid = self.root_nid
        for part in parts:
            match = None
            for name, cnid, _ in self.list_dir(nid):
                if name == part:
                    match = cnid
                    break
            if match is None:
                raise RuntimeError(f"path {target_path!r} not found in EROFS partition")
            nid = match
        return self.read_inode(nid)

    def walk(self, nid: int | None = None, prefix: str = ""):
        if nid is None:
            nid = self.root_nid
        for name, cnid, ftype in self.list_dir(nid):
            if name in (".", ".."):
                continue
            path = f"{prefix}/{name}"
            inode = self.read_inode(cnid)
            yield path, ftype, inode
            if ftype == 2:
                yield from self.walk(cnid, path)

    def inspect_single_block_zstd(self, inode: dict) -> tuple[int, bytes, int]:
        """Verify `inode` is a single-block zstd compressed file; return (blkaddr, plain, fhd)."""
        if inode["layout"] != EROFS_INODE_FLAT_COMPRESSION:
            raise RuntimeError(f"expected FLAT_COMPRESSION (3), got layout={inode['layout']}")
        if inode["u"] != 1:
            raise RuntimeError(f"expected single compressed block (u=1), got u={inode['u']}")
        if not (self.feature_incompat & EROFS_FEATURE_INCOMPAT_ZERO_PADDING):
            raise RuntimeError("EROFS partition lacks ZERO_PADDING incompat feature")

        hdr_off = (inode["tail_off"] + 7) & ~7
        hdr = self._pread(hdr_off, 16)
        h_frag, h_advise, h_alg, h_cbits = struct.unpack_from("<IHBB", hdr, 0)
        if h_frag != 0 or h_cbits != 0:
            raise RuntimeError(f"unsupported z_erofs_map_header frag={h_frag} cbits={h_cbits}")
        if (h_alg & 0x0F) != EROFS_ZSTD_ALG_ID:
            raise RuntimeError(f"expected zstd algorithm (3), got {h_alg & 0x0F}")

        n_lclusters = (inode["size"] + self.blksz - 1) // self.blksz
        if n_lclusters > 2:
            raise RuntimeError(
                f"expected <= 2 logical clusters for single-block patch, got {n_lclusters}"
            )
        pack = hdr[8:16]
        startblk = struct.unpack_from("<I", pack, 4)[0]
        bits = int.from_bytes(pack[:4], "little")
        type0 = (bits >> 12) & 3
        lo0 = bits & 0xFFF
        if type0 != 1 or lo0 != 0:
            raise RuntimeError(f"unexpected lcluster 0: type={type0} lo={lo0}")
        if n_lclusters == 2:
            type1 = (bits >> 28) & 3
            lo1 = (bits >> 16) & 0xFFF
            expected_lo1 = inode["size"] % self.blksz
            # Either NONHEAD (2) or EOF PLAIN marker (0 at i_size % blksz).
            if not (type1 == 2 or (type1 == 0 and lo1 == expected_lo1)):
                raise RuntimeError(f"unexpected lcluster 1: type={type1} lo=0x{lo1:x}")

        raw = self._pread(startblk * self.blksz, self.blksz)
        nz = 0
        while nz < len(raw) and raw[nz] == 0:
            nz += 1
        frame = raw[nz:]
        plain = _zstd_decompress(frame)
        if len(plain) != inode["size"]:
            raise RuntimeError(
                f"decompressed size {len(plain)} != inode size {inode['size']}"
            )
        return startblk, plain, frame[4]

    def assert_block_exclusive(self, target_blk: int, owner_path: str) -> None:
        """Ensure no other inode in the EROFS partition references `target_blk`."""
        for path, _, ino in self.walk():
            if path == owner_path:
                continue
            layout = ino["layout"]
            if layout in (EROFS_INODE_FLAT_PLAIN, EROFS_INODE_FLAT_INLINE):
                full_blocks = ino["size"] // self.blksz
                if layout == EROFS_INODE_FLAT_PLAIN and ino["size"] % self.blksz:
                    full_blocks += 1
                if full_blocks > 0 and ino["u"] <= target_blk < ino["u"] + full_blocks:
                    raise RuntimeError(
                        f"block {target_blk} is also referenced by {path} (plain/inline)"
                    )
            elif layout == EROFS_INODE_FLAT_COMPRESSION:
                hdr_off = (ino["tail_off"] + 7) & ~7
                hdr = self._pread(hdr_off, 48)
                h_advise = struct.unpack_from("<H", hdr, 4)[0]
                pos = hdr_off + 8
                c4 = (32 - (pos % 32)) // 4
                if c4 == 8:
                    c4 = 0
                if (h_advise & 1) and c4 == 0 and ino["size"] >= 16 * self.blksz:
                    sb = struct.unpack_from("<I", hdr, 8 + 28)[0]
                else:
                    sb = struct.unpack_from("<I", hdr, 8 + 4)[0]
                cblks = ino["u"]
                if cblks > 0 and sb <= target_blk < sb + cblks:
                    raise RuntimeError(
                        f"block {target_blk} falls in compressed range [{sb}, {sb + cblks}) of {path}"
                    )


def transform_vendor_build_prop(original: bytes) -> bytes:
    """Apply build.prop tuning while preserving exact uncompressed byte length."""
    target_len = len(original)
    text = original.decode("utf-8")
    lines = text.splitlines(keepends=True)

    # Verify expected baseline lines exist before editing.
    for old_line, _ in VENDOR_PROP_REPLACEMENTS:
        if not any(line.rstrip("\r\n") == old_line for line in lines):
            raise RuntimeError(f"vendor:/build.prop missing expected line {old_line!r}")

    existing_keys = {
        line.split("=", 1)[0].strip()
        for line in lines
        if line.strip() and not line.lstrip().startswith("#") and "=" in line
    }
    for addition in VENDOR_PROP_ADDITIONS:
        key = addition.split("=", 1)[0]
        if key in existing_keys:
            raise RuntimeError(f"vendor:/build.prop already defines {key!r}")

    replacements = dict(VENDOR_PROP_REPLACEMENTS)
    before_eof: list[str] = []
    after_eof: list[str] = []
    saw_eof = False
    skip_next_commented_prop = False
    for line in lines:
        stripped = line.rstrip("\r\n")
        if saw_eof:
            after_eof.append(line)
            continue
        if stripped.startswith("# Removed by post_process_props.py"):
            skip_next_commented_prop = True
            continue
        if skip_next_commented_prop and stripped.startswith("#") and "=" in stripped:
            skip_next_commented_prop = False
            continue
        skip_next_commented_prop = False

        if stripped in replacements:
            before_eof.append(replacements[stripped] + "\n")
        elif stripped == "# end of file":
            saw_eof = True
            before_eof.append("# Andarium scroll and frame-pacing tuning\n")
            for addition in VENDOR_PROP_ADDITIONS:
                before_eof.append(addition + "\n")
            after_eof.append(line)
        else:
            before_eof.append(line)

    if not saw_eof:
        raise RuntimeError("vendor:/build.prop missing `# end of file` marker")

    body_without_eof = "".join(before_eof).encode("utf-8")
    eof_tail = "".join(after_eof).encode("utf-8")
    slack = target_len - len(body_without_eof) - len(eof_tail)
    if slack < 0:
        raise RuntimeError(
            f"patched vendor:/build.prop exceeds original length by {-slack} bytes"
        )

    # Pad with clean <=78-char `#` comment lines so exact byte size stays identical.
    pad_chunks: list[bytes] = []
    remaining = slack
    while remaining > 0:
        if remaining == 1:
            pad_chunks.append(b"\n")
            remaining -= 1
        elif remaining <= 78:
            pad_chunks.append(b"#" + b" " * (remaining - 2) + b"\n")
            remaining = 0
        else:
            # Leave at least 2 bytes if the remainder would be 1.
            take = 78 if remaining - 78 != 1 else 76
            pad_chunks.append(b"#" + b" " * (take - 2) + b"\n")
            remaining -= take

    patched = body_without_eof + b"".join(pad_chunks) + eof_tail
    if len(patched) != target_len:
        raise RuntimeError(f"padding math error: {len(patched)} != {target_len}")
    return patched


def transform_cmdline(original: str) -> str:
    """Append `sysctl.vm.page-cluster=0` once, preserving trailing newline."""
    if "\0" in original:
        raise RuntimeError("kernel command line contains NUL byte")
    words = original.split()
    if "androidboot.boot_devices=uml-blkdev.0,uml-blkdev.1" not in words:
        raise RuntimeError("kernel command line lacks required androidboot.boot_devices")
    if any(w.startswith("sysctl.vm.page-cluster=") for w in words):
        raise RuntimeError("kernel command line already specifies sysctl.vm.page-cluster")
    stripped = original.rstrip("\r\n")
    return f"{stripped} {CMDLINE_ADDITION}\n"


def _load_partitions(system_dir: Path) -> tuple[int, dict[str, dict]]:
    layout_path = system_dir / "guest" / "partition-layout.json"
    layout = json.loads(layout_path.read_text(encoding="utf-8"))
    disk = layout["system_disk"]
    parts = {p["name"]: p for p in disk["partitions"]}
    return int(disk["size_bytes"]), parts


def patch_andarium_system(system_dir: Path) -> None:
    expected_disk_size, parts = _load_partitions(system_dir)
    cmdline_path = system_dir / "boot" / "kernel-command-line.txt"
    disk_path = system_dir / "guest" / "system.img"

    if disk_path.stat().st_size != expected_disk_size:
        raise RuntimeError(
            f"system.img size {disk_path.stat().st_size} != layout {expected_disk_size}"
        )

    # 1. Patch boot/kernel-command-line.txt
    new_cmdline = transform_cmdline(cmdline_path.read_text(encoding="utf-8"))
    cmdline_path.write_text(new_cmdline, encoding="utf-8", newline="\n")

    # 2. Patch vendor:/build.prop and system_ext:/etc/build.prop in-place
    vendor_meta = parts["vendor"]
    sysext_meta = parts["system_ext"]

    with disk_path.open("r+b") as stream:
        vendor = ErofsPartition(stream, vendor_meta["start_bytes"], vendor_meta["size_bytes"])
        vprop_ino = vendor.find("/build.prop")
        vprop_blk, vprop_orig, orig_fhd = vendor.inspect_single_block_zstd(vprop_ino)
        vendor.assert_block_exclusive(vprop_blk, "/build.prop")

        # Cross-check compressor output format against upstream EROFS frame header.
        recompr_orig = _zstd_compress_level15(vprop_orig)
        if recompr_orig[4] != orig_fhd:
            raise RuntimeError(
                f"compressor frame header 0x{recompr_orig[4]:02x} != upstream 0x{orig_fhd:02x}"
            )

        vprop_patched = transform_vendor_build_prop(vprop_orig)
        vprop_zstd = _zstd_compress_level15(vprop_patched)
        if vprop_zstd[4] != orig_fhd:
            raise RuntimeError(
                f"patched frame header 0x{vprop_zstd[4]:02x} != upstream 0x{orig_fhd:02x}"
            )
        if len(vprop_zstd) > vendor.blksz:
            raise RuntimeError(
                f"compressed vendor:/build.prop ({len(vprop_zstd)} B) exceeds 4096 B block"
            )
        padded_blk = b"\x00" * (vendor.blksz - len(vprop_zstd)) + vprop_zstd

        sysext = ErofsPartition(stream, sysext_meta["start_bytes"], sysext_meta["size_bytes"])
        seprop_ino = sysext.find("/etc/build.prop")
        if seprop_ino["layout"] != EROFS_INODE_FLAT_INLINE:
            raise RuntimeError(
                f"expected system_ext:/etc/build.prop inline (2), got {seprop_ino['layout']}"
            )
        if seprop_ino["size"] >= sysext.blksz:
            raise RuntimeError(
                f"unexpected multi-block system_ext:/etc/build.prop size {seprop_ino['size']}"
            )
        seprop_orig = sysext.read_plain_or_inline(seprop_ino)
        if seprop_orig.count(SYSTEM_EXT_PROP_OLD) != 1:
            raise RuntimeError(
                "system_ext:/etc/build.prop does not contain exactly one "
                "service.sf.prime_shader_cache=0 line"
            )
        seprop_patched = seprop_orig.replace(SYSTEM_EXT_PROP_OLD, SYSTEM_EXT_PROP_NEW, 1)
        assert len(seprop_patched) == len(seprop_orig)

        # Write vendor single 4 KiB block in-place
        stream.seek(vendor_meta["start_bytes"] + vprop_blk * vendor.blksz)
        stream.write(padded_blk)

        # Write system_ext inline build.prop in-place
        stream.seek(sysext_meta["start_bytes"] + seprop_ino["tail_off"])
        stream.write(seprop_patched)
        stream.flush()

    if disk_path.stat().st_size != expected_disk_size:
        raise RuntimeError("system.img size changed after in-place patch")

    print(
        f"Patched andarium-system cleanly: "
        f"cmdline (+{CMDLINE_ADDITION}), "
        f"vendor:/build.prop (blk {vprop_blk}, zstd {len(vprop_zstd)}/4096 B), "
        f"system_ext:/etc/build.prop (prime_shader_cache=1)"
    )


def _sha256_range(path: Path, start: int, length: int) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        f.seek(start)
        rem = length
        while rem > 0:
            chunk = f.read(min(rem, 4 * 1024 * 1024))
            if not chunk:
                raise RuntimeError(f"unexpected EOF reading {path}")
            h.update(chunk)
            rem -= len(chunk)
    return h.hexdigest()


def verify_andarium_system(upstream_dir: Path, patched_dir: Path) -> None:
    """Verify patched andarium-system against upstream byte-for-byte outside our exact edits."""
    expected_disk_size, parts = _load_partitions(upstream_dir)

    # 1. All files except cmdline & system.img must match byte-for-byte
    up_files = sorted(p.relative_to(upstream_dir) for p in upstream_dir.rglob("*") if p.is_file())
    pa_files = sorted(p.relative_to(patched_dir) for p in patched_dir.rglob("*") if p.is_file())
    if up_files != pa_files:
        raise RuntimeError(f"file set mismatch: {up_files} != {pa_files}")

    allowed_changed = {
        Path("boot/kernel-command-line.txt"),
        Path("guest/system.img"),
    }
    for rel in up_files:
        if rel in allowed_changed:
            continue
        if (upstream_dir / rel).read_bytes() != (patched_dir / rel).read_bytes():
            raise RuntimeError(f"unexpected modification in {rel}")

    # 2. Verify cmdline exact transformation
    up_cmd = (upstream_dir / "boot/kernel-command-line.txt").read_text(encoding="utf-8")
    pa_cmd = (patched_dir / "boot/kernel-command-line.txt").read_text(encoding="utf-8")
    if pa_cmd != transform_cmdline(up_cmd):
        raise RuntimeError("boot/kernel-command-line.txt does not match expected transformation")

    # 3. Verify system.img size, GPT tables, untouched partitions, and exact diff regions
    up_disk = upstream_dir / "guest/system.img"
    pa_disk = patched_dir / "guest/system.img"
    if pa_disk.stat().st_size != expected_disk_size:
        raise RuntimeError(
            f"patched system.img size {pa_disk.stat().st_size} != {expected_disk_size}"
        )

    # Protective MBR + primary GPT (first 20480 bytes before init_boot)
    first_start = min(p["start_bytes"] for p in parts.values())
    last_end = max(p["start_bytes"] + p["size_bytes"] for p in parts.values())
    if _sha256_range(up_disk, 0, first_start) != _sha256_range(pa_disk, 0, first_start):
        raise RuntimeError("MBR / primary GPT modified")
    if _sha256_range(up_disk, last_end, expected_disk_size - last_end) != _sha256_range(
        pa_disk, last_end, expected_disk_size - last_end
    ):
        raise RuntimeError("backup GPT modified")

    for name, meta in parts.items():
        if name in ("vendor", "system_ext"):
            continue
        if _sha256_range(up_disk, meta["start_bytes"], meta["size_bytes"]) != _sha256_range(
            pa_disk, meta["start_bytes"], meta["size_bytes"]
        ):
            raise RuntimeError(f"untouched partition {name!r} was modified")

    # Verify vendor: ONLY the 1 4096-byte block of /build.prop changed
    vm = parts["vendor"]
    with pa_disk.open("rb") as pf:
        vendor = ErofsPartition(pf, vm["start_bytes"], vm["size_bytes"])
        vino = vendor.find("/build.prop")
        vblk, vplain, pfhd = vendor.inspect_single_block_zstd(vino)
        vendor.assert_block_exclusive(vblk, "/build.prop")
    with up_disk.open("rb") as uf:
        uvendor = ErofsPartition(uf, vm["start_bytes"], vm["size_bytes"])
        uvblk, uvplain, ufhd = uvendor.inspect_single_block_zstd(uvendor.find("/build.prop"))
    if vblk != uvblk or pfhd != ufhd or vplain != transform_vendor_build_prop(uvplain):
        raise RuntimeError("vendor:/build.prop content or frame header mismatch")
    vblk_abs = vm["start_bytes"] + vblk * 4096
    if _sha256_range(up_disk, vm["start_bytes"], vblk * 4096) != _sha256_range(
        pa_disk, vm["start_bytes"], vblk * 4096
    ):
        raise RuntimeError("vendor bytes before /build.prop block changed")
    after_off = vblk_abs + 4096
    after_len = (vm["start_bytes"] + vm["size_bytes"]) - after_off
    if _sha256_range(up_disk, after_off, after_len) != _sha256_range(
        pa_disk, after_off, after_len
    ):
        raise RuntimeError("vendor bytes after /build.prop block changed")

    # Verify system_ext: ONLY the single byte inside /etc/build.prop changed
    sm = parts["system_ext"]
    with pa_disk.open("rb") as pf:
        se = ErofsPartition(pf, sm["start_bytes"], sm["size_bytes"])
        seino = se.find("/etc/build.prop")
        seplain = se.read_plain_or_inline(seino)
    with up_disk.open("rb") as uf:
        use = ErofsPartition(uf, sm["start_bytes"], sm["size_bytes"])
        useino = use.find("/etc/build.prop")
        useplain = use.read_plain_or_inline(useino)
    if seino["tail_off"] != useino["tail_off"] or seplain != useplain.replace(
        SYSTEM_EXT_PROP_OLD, SYSTEM_EXT_PROP_NEW, 1
    ):
        raise RuntimeError("system_ext:/etc/build.prop content mismatch")
    se_abs = sm["start_bytes"] + seino["tail_off"]
    if _sha256_range(up_disk, sm["start_bytes"], seino["tail_off"]) != _sha256_range(
        pa_disk, sm["start_bytes"], seino["tail_off"]
    ):
        raise RuntimeError("system_ext bytes before /etc/build.prop changed")
    se_after = se_abs + seino["size"]
    se_after_len = (sm["start_bytes"] + sm["size_bytes"]) - se_after
    if _sha256_range(up_disk, se_after, se_after_len) != _sha256_range(
        pa_disk, se_after, se_after_len
    ):
        raise RuntimeError("system_ext bytes after /etc/build.prop changed")

    # Verify all required properties parse cleanly
    vprops = _parse_props(vplain.decode("utf-8"))
    assert vprops["ro.surface_flinger.supports_background_blur"] == "0"
    assert vprops["ro.surface_flinger.max_frame_buffer_acquired_buffers"] == "3"
    assert vprops["ro.surface_flinger.enable_layer_caching"] == "true"
    assert vprops["ro.surface_flinger.use_context_priority"] == "true"
    assert vprops["dalvik.vm.dex2oat-threads"] == "2"
    assert vprops["dalvik.vm.background-dex2oat-threads"] == "1"

    seprops = _parse_props(seplain.decode("utf-8"))
    assert seprops["service.sf.prime_shader_cache"] == "1"

    print(
        f"Verified patched andarium-system cleanly: "
        f"5 untouched partitions + GPT + manifest + layout bit-identical; "
        f"vendor blk {vblk} + system_ext inline prop + cmdline exact match"
    )


def _parse_props(text: str) -> dict[str, str]:
    props: dict[str, str] = {}
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        props[k.strip()] = v.strip()
    return props


def selftest_unit() -> None:
    """Fast unit tests for cmdline, vendor build.prop padding, and zstd frame format."""
    cmd_in = "init=/init androidboot.boot_devices=uml-blkdev.0,uml-blkdev.1\n"
    cmd_out = transform_cmdline(cmd_in)
    assert cmd_out == "init=/init androidboot.boot_devices=uml-blkdev.0,uml-blkdev.1 sysctl.vm.page-cluster=0\n"
    try:
        transform_cmdline(cmd_out)
    except RuntimeError:
        pass
    else:
        raise AssertionError("double-patching cmdline should fail")

    sample_vendor_prop = (
        "# header\n"
        + "\n".join(f"ro.test.pad{i}=value_{i:03d}_abcdef0123456789" for i in range(110))
        + "\n"
        "# Removed by post_process_props.py because overridden by ro.carrier=unknown\n"
        "#ro.carrier?=unknown\n"
        "# Removed by post_process_props.py because overridden by ro.zygote=zygote64_32\n"
        "#ro.zygote?=zygote32\n"
        "# Removed by post_process_props.py because ro.soc.manufacturer is a disallowed key\n"
        "#ro.soc.manufacturer=Google\n"
        "# Removed by post_process_props.py because ro.soc.model is a disallowed key\n"
        "#ro.soc.model=vsoc_arm64_pgagnostic\n"
        "ro.surface_flinger.running_without_sync_framework=true\n"
        "ro.surface_flinger.supports_background_blur=1\n"
        "# end of file\n\n"
    ).encode("utf-8")
    patched = transform_vendor_build_prop(sample_vendor_prop)
    assert len(patched) == len(sample_vendor_prop)
    props = _parse_props(patched.decode("utf-8"))
    assert props["ro.surface_flinger.supports_background_blur"] == "0"
    assert props["ro.surface_flinger.max_frame_buffer_acquired_buffers"] == "3"
    assert props["ro.surface_flinger.enable_layer_caching"] == "true"
    assert props["ro.surface_flinger.use_context_priority"] == "true"
    assert props["dalvik.vm.dex2oat-threads"] == "2"
    assert props["dalvik.vm.background-dex2oat-threads"] == "1"
    for line in patched.decode("utf-8").splitlines():
        assert len(line) <= 78 or not line.startswith("# ")

    frame = _zstd_compress_level15(patched)
    assert frame[4] == 0x60, f"expected fhd=0x60, got 0x{frame[4]:02x}"
    assert len(frame) <= 4096
    assert _zstd_decompress(frame) == patched
    print(f"selftest-unit PASSED (len={len(patched)}, zstd={len(frame)}/4096, fhd=0x{frame[4]:02x})")


def selftest_erofs() -> None:
    """Build real zstd EROFS images with mkfs.erofs, patch in-place, and verify with fsck.erofs."""
    mkfs = shutil.which("mkfs.erofs")
    fsck = shutil.which("fsck.erofs")
    if not mkfs or not fsck:
        raise RuntimeError("selftest-erofs requires mkfs.erofs and fsck.erofs on PATH")

    sample_vendor_prop = (
        "# header\n"
        + "\n".join(f"ro.test.pad{i}=value_{i:03d}_abcdef0123456789" for i in range(110))
        + "\n"
        "# Removed by post_process_props.py because overridden by ro.carrier=unknown\n"
        "#ro.carrier?=unknown\n"
        "# Removed by post_process_props.py because overridden by ro.zygote=zygote64_32\n"
        "#ro.zygote?=zygote32\n"
        "# Removed by post_process_props.py because ro.soc.manufacturer is a disallowed key\n"
        "#ro.soc.manufacturer=Google\n"
        "# Removed by post_process_props.py because ro.soc.model is a disallowed key\n"
        "#ro.soc.model=vsoc_arm64_pgagnostic\n"
        "ro.surface_flinger.running_without_sync_framework=true\n"
        "ro.surface_flinger.supports_background_blur=1\n"
        "# end of file\n"
    ).encode("utf-8")
    assert len(sample_vendor_prop) > 4096

    sample_sysext_prop = (
        "# system_ext header\n"
        "ro.product.system_ext.name=lineage_andarium\n"
        "service.sf.prime_shader_cache=0\n"
        "ro.adb.secure=1\n"
        "# end of file\n"
    ).encode("utf-8")
    assert len(sample_sysext_prop) < 4096

    with tempfile.TemporaryDirectory(prefix="andarium-erofs-selftest-") as tmp:
        root = Path(tmp)
        v_src = root / "vendor_src"
        (v_src / "etc").mkdir(parents=True)
        (v_src / "build.prop").write_bytes(sample_vendor_prop)
        (v_src / "etc" / "untouched.txt").write_bytes(b"untouched-vendor-payload\n" * 400)

        se_src = root / "sysext_src"
        (se_src / "etc").mkdir(parents=True)
        (se_src / "etc" / "build.prop").write_bytes(sample_sysext_prop)
        (se_src / "etc" / "untouched.txt").write_bytes(b"untouched-sysext-payload\n" * 400)

        v_img = root / "vendor.img"
        se_img = root / "system_ext.img"
        subprocess.run(
            [mkfs, "-zzstd,15", "-C", "16384", "-T", "1230768000", str(v_img), str(v_src)],
            check=True,
        )
        subprocess.run(
            [mkfs, "-zzstd,15", "-C", "16384", "-T", "1230768000", str(se_img), str(se_src)],
            check=True,
        )

        # Assemble minimal synthetic disk with both partitions aligned at 4096
        v_bytes = v_img.read_bytes()
        se_bytes = se_img.read_bytes()
        header_pad = b"\x00" * 20480
        se_start = len(header_pad)
        v_start = se_start + len(se_bytes)
        tail_pad = b"\x00" * 20480
        disk_bytes = header_pad + se_bytes + v_bytes + tail_pad

        up_dir = root / "upstream"
        (up_dir / "boot").mkdir(parents=True)
        (up_dir / "guest").mkdir(parents=True)
        (up_dir / "boot" / "kernel-command-line.txt").write_text(
            "init=/init androidboot.boot_devices=uml-blkdev.0,uml-blkdev.1\n",
            encoding="utf-8",
        )
        (up_dir / "guest" / "system.img").write_bytes(disk_bytes)
        (up_dir / "guest" / "partition-layout.json").write_text(
            json.dumps(
                {
                    "system_disk": {
                        "size_bytes": len(disk_bytes),
                        "partitions": [
                            {
                                "name": "system_ext",
                                "start_bytes": se_start,
                                "size_bytes": len(se_bytes),
                            },
                            {
                                "name": "vendor",
                                "start_bytes": v_start,
                                "size_bytes": len(v_bytes),
                            },
                        ],
                    }
                }
            ),
            encoding="utf-8",
        )

        pa_dir = root / "patched"
        shutil.copytree(up_dir, pa_dir)
        patch_andarium_system(pa_dir)
        verify_andarium_system(up_dir, pa_dir)

        # Slice patched partitions back out and verify with real fsck.erofs --extract!
        patched_disk = (pa_dir / "guest" / "system.img").read_bytes()
        v_patched = root / "vendor_patched.img"
        se_patched = root / "sysext_patched.img"
        v_patched.write_bytes(patched_disk[v_start : v_start + len(v_bytes)])
        se_patched.write_bytes(patched_disk[se_start : se_start + len(se_bytes)])

        v_out = root / "vendor_extracted"
        se_out = root / "sysext_extracted"
        subprocess.run([fsck, f"--extract={v_out}", str(v_patched)], check=True)
        subprocess.run([fsck, f"--extract={se_out}", str(se_patched)], check=True)

        assert (v_out / "build.prop").read_bytes() == transform_vendor_build_prop(
            sample_vendor_prop
        )
        assert (v_out / "etc" / "untouched.txt").read_bytes() == (
            v_src / "etc" / "untouched.txt"
        ).read_bytes()
        assert (se_out / "etc" / "build.prop").read_bytes() == sample_sysext_prop.replace(
            SYSTEM_EXT_PROP_OLD, SYSTEM_EXT_PROP_NEW, 1
        )
        assert (se_out / "etc" / "untouched.txt").read_bytes() == (
            se_src / "etc" / "untouched.txt"
        ).read_bytes()
        print("selftest-erofs PASSED with real mkfs.erofs + fsck.erofs")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_patch = sub.add_parser("patch", help="Patch a staged andarium-system directory in place")
    p_patch.add_argument("system_dir", type=Path)

    p_verify = sub.add_parser("verify", help="Verify a patched andarium-system against upstream")
    p_verify.add_argument("--upstream", type=Path, required=True)
    p_verify.add_argument("--patched", type=Path, required=True)

    sub.add_parser(
        "selftest-unit",
        help="Run unit tests for cmdline, build.prop exact-length padding, and zstd frame format",
    )
    sub.add_parser(
        "selftest-erofs",
        help="Run end-to-end EROFS patch + fsck.erofs verification using erofs-utils",
    )

    args = parser.parse_args()
    if args.cmd == "patch":
        patch_andarium_system(args.system_dir)
    elif args.cmd == "verify":
        verify_andarium_system(args.upstream, args.patched)
    elif args.cmd == "selftest-unit":
        selftest_unit()
    elif args.cmd == "selftest-erofs":
        selftest_erofs()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
