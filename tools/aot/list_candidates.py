#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Inspect an accepted Android release and report uncovered read-only AOT candidates.

Scans all read-only partitions in the release's partition-layout.json and any APEX
payloads under /system/system/apex, classifies standalone arm64 .so/.odex/.oat ELFs
that are not yet covered by tools/aot/libraries.txt or an existing AOT manifest, and
also inventories arm64 shared libraries embedded inside read-only APKs (such as
WebView) so P1/P2 candidate selection rests on exact r33 image facts.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import argparse
import dataclasses
import hashlib
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import zipfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))

import elf64  # noqa: E402
import rewrite  # noqa: E402

READONLY_PARTITIONS = ("system", "system_ext", "product", "vendor", "odm")
ELF_SUFFIXES = (".so", ".odex", ".oat")
MAX_GUEST_PATH_BYTES = 95


@dataclasses.dataclass(frozen=True)
class StandaloneCandidate:
    guest_path: str
    partition: str
    sha256: str
    file_bytes: int
    exec_bytes: int
    function_count: int
    readonly_app_unit_ok: bool
    path_fits_header: bool
    rewritable: bool
    reason: str = ""


@dataclasses.dataclass(frozen=True)
class EmbeddedApkLib:
    apk_guest_path: str
    entry_name: str
    file_bytes: int
    compressed: bool
    page_aligned_4k: bool


def _guest_path_for(partition: str, relative: pathlib.PurePosixPath) -> str:
    rel = relative.as_posix().lstrip("/")
    if partition == "system":
        # Android system-as-root places /system under system/ inside the system partition.
        if rel.startswith("system/"):
            return "/" + rel
        return "/system/" + rel
    if partition.startswith("apex:"):
        apex_name = partition.split(":", 1)[1]
        return f"/apex/{apex_name}/{rel}"
    return f"/{partition}/{rel}"


def _inspect_elf(host_path: pathlib.Path, guest_path: str, partition: str) -> StandaloneCandidate | None:
    try:
        data = host_path.read_bytes()
    except OSError:
        return None
    if len(data) < 64 or data[:4] != b"\x7fELF":
        return None
    if data[4:7] != b"\x02\x01\x01":
        return None
    digest = hashlib.sha256(data).hexdigest()
    path_ok = len(guest_path.encode("utf-8")) <= MAX_GUEST_PATH_BYTES
    app_unit_ok = bool(rewrite.APP_UNIT_PATH.fullmatch(guest_path)) and path_ok
    try:
        parsed = elf64.Elf(data)
        if not parsed.has_executable_segment():
            return StandaloneCandidate(
                guest_path=guest_path,
                partition=partition,
                sha256=digest,
                file_bytes=len(data),
                exec_bytes=0,
                function_count=0,
                readonly_app_unit_ok=app_unit_ok,
                path_fits_header=path_ok,
                rewritable=False,
                reason="no executable segment",
            )
        seg = parsed.executable_segment()
        funcs = parsed.functions()
        return StandaloneCandidate(
            guest_path=guest_path,
            partition=partition,
            sha256=digest,
            file_bytes=len(data),
            exec_bytes=seg.filesz,
            function_count=len(funcs),
            readonly_app_unit_ok=app_unit_ok,
            path_fits_header=path_ok,
            rewritable=len(funcs) > 0,
            reason="" if funcs else "no functions",
        )
    except elf64.ElfError as error:
        return StandaloneCandidate(
            guest_path=guest_path,
            partition=partition,
            sha256=digest,
            file_bytes=len(data),
            exec_bytes=0,
            function_count=0,
            readonly_app_unit_ok=app_unit_ok,
            path_fits_header=path_ok,
            rewritable=False,
            reason=str(error),
        )


def _inspect_apk(host_path: pathlib.Path, apk_guest_path: str) -> list[EmbeddedApkLib]:
    found: list[EmbeddedApkLib] = []
    try:
        with zipfile.ZipFile(host_path, "r") as archive:
            for info in archive.infolist():
                if not info.filename.endswith(".so"):
                    continue
                if "arm64-v8a" not in info.filename and "arm64" not in info.filename:
                    continue
                # Estimate data offset from local file header (30 + filename + extra).
                compressed = info.compress_type != zipfile.ZIP_STORED
                aligned = False
                if not compressed:
                    try:
                        with open(host_path, "rb") as raw:
                            raw.seek(info.header_offset + 26)
                            hdr = raw.read(4)
                            if len(hdr) == 4:
                                name_len = int.from_bytes(hdr[:2], "little")
                                extra_len = int.from_bytes(hdr[2:4], "little")
                                data_offset = info.header_offset + 30 + name_len + extra_len
                                aligned = (data_offset % 4096) == 0
                    except OSError:
                        aligned = False
                found.append(EmbeddedApkLib(
                    apk_guest_path=apk_guest_path,
                    entry_name=info.filename,
                    file_bytes=info.file_size,
                    compressed=compressed,
                    page_aligned_4k=aligned,
                ))
    except (OSError, zipfile.BadZipFile):
        return []
    return found


def scan_roots(
    roots: dict[str, pathlib.Path],
    covered_paths: set[str],
    covered_sha256s: set[str],
) -> tuple[list[StandaloneCandidate], list[EmbeddedApkLib]]:
    candidates: list[StandaloneCandidate] = []
    embedded: list[EmbeddedApkLib] = []
    seen_sha256 = set(covered_sha256s)

    for partition, root in sorted(roots.items()):
        if not root.is_dir():
            continue
        for dirpath, _dirnames, filenames in os.walk(root):
            base = pathlib.Path(dirpath)
            for name in sorted(filenames):
                host_path = base / name
                if host_path.is_symlink() or not host_path.is_file():
                    continue
                rel = pathlib.PurePosixPath(host_path.relative_to(root).as_posix())
                guest_path = _guest_path_for(partition, rel)
                if name.endswith(".apk"):
                    embedded.extend(_inspect_apk(host_path, guest_path))
                    continue
                if not name.endswith(ELF_SUFFIXES):
                    continue
                if guest_path in covered_paths:
                    continue
                candidate = _inspect_elf(host_path, guest_path, partition)
                if candidate is None:
                    continue
                if candidate.sha256 in seen_sha256:
                    continue
                seen_sha256.add(candidate.sha256)
                candidates.append(candidate)

    candidates.sort(key=lambda item: (-item.exec_bytes, item.guest_path))
    embedded.sort(key=lambda item: (-item.file_bytes, item.apk_guest_path, item.entry_name))
    return candidates, embedded


def load_covered(manifest_path: pathlib.Path | None, libraries_file: pathlib.Path | None
                 ) -> tuple[set[str], set[str]]:
    paths: set[str] = set()
    digests: set[str] = set()
    if libraries_file is not None and libraries_file.is_file():
        for line in libraries_file.read_text(encoding="utf-8").splitlines():
            stripped = line.strip()
            if not stripped or stripped.startswith("#"):
                continue
            parts = stripped.split(None, 1)
            if len(parts) == 2 and parts[0] == "library":
                paths.add(parts[1])
    if manifest_path is not None and manifest_path.is_file():
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for entry in manifest.get("libraries", []):
            if isinstance(entry, dict):
                if isinstance(entry.get("path"), str):
                    paths.add(entry["path"])
                if isinstance(entry.get("sha256"), str):
                    digests.add(entry["sha256"])
    return paths, digests


def extract_release_roots(release: pathlib.Path, fsck_erofs: pathlib.Path, work: pathlib.Path
                          ) -> dict[str, pathlib.Path]:
    extract_script = pathlib.Path(__file__).resolve().parent / "extract_image.py"
    layout = json.loads((release / "guest" / "partition-layout.json").read_text(encoding="utf-8"))
    available = {p["name"] for p in layout["system_disk"]["partitions"]}
    roots: dict[str, pathlib.Path] = {}
    for part in READONLY_PARTITIONS:
        if part not in available:
            continue
        out = work / f"part-{part}"
        subprocess.run(
            [sys.executable, str(extract_script),
             "--release", str(release),
             "--partition", part,
             "--fsck-erofs", str(fsck_erofs),
             "--out", str(out)],
            check=True,
        )
        roots[part] = out / "root"

    system_root = roots.get("system")
    if system_root is not None:
        apex_dir = system_root / "system" / "apex"
        if apex_dir.is_dir():
            for apex_file in sorted(apex_dir.glob("*.apex")):
                apex_name = apex_file.stem
                out = work / f"apex-{apex_name}"
                result = subprocess.run(
                    [sys.executable, str(extract_script),
                     "--release", str(release),
                     "--apex", apex_name,
                     "--system-root", str(system_root),
                     "--fsck-erofs", str(fsck_erofs),
                     "--out", str(out)],
                    capture_output=True,
                    text=True,
                )
                if result.returncode == 0 and (out / "root").is_dir():
                    roots[f"apex:{apex_name}"] = out / "root"
    return roots


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--release", type=pathlib.Path, required=True,
                        help="accepted Android release directory")
    parser.add_argument("--fsck-erofs", type=pathlib.Path, required=True,
                        help="Zstandard-capable fsck.erofs binary")
    parser.add_argument("--manifest", type=pathlib.Path,
                        help="existing AOT manifest.json to exclude covered libraries")
    parser.add_argument("--libraries", type=pathlib.Path,
                        default=pathlib.Path(__file__).resolve().parent / "libraries.txt",
                        help="libraries.txt file to exclude listed libraries")
    parser.add_argument("--top", type=int, default=40,
                        help="maximum entries printed per category")
    parser.add_argument("--json", type=pathlib.Path, dest="json_out",
                        help="optional JSON output file")
    args = parser.parse_args(argv)

    covered_paths, covered_sha256s = load_covered(args.manifest, args.libraries)
    with tempfile.TemporaryDirectory(prefix="aot-candidates-") as scratch:
        roots = extract_release_roots(args.release, args.fsck_erofs, pathlib.Path(scratch))
        candidates, embedded = scan_roots(roots, covered_paths, covered_sha256s)

    rewritable = [c for c in candidates if c.rewritable]
    app_units = [c for c in rewritable if c.readonly_app_unit_ok]
    system_libs = [c for c in rewritable if not c.readonly_app_unit_ok]

    print(f"Uncovered rewritable arm64 ELFs: {len(rewritable)} total "
          f"({len(system_libs)} system/vendor/apex, {len(app_units)} readonly-app-unit)")

    print(f"\nTop {min(args.top, len(system_libs))} uncovered system/vendor/apex ELFs:")
    for item in system_libs[:args.top]:
        fit = "ok" if item.path_fits_header else "path>95B"
        print(f"  {item.exec_bytes / (1 << 20):6.2f} MiB exec  {item.function_count:6d} funcs  "
              f"[{fit:8s}]  {item.guest_path}")

    print(f"\nTop {min(args.top, len(app_units))} uncovered --readonly-app-unit candidates:")
    for item in app_units[:args.top]:
        print(f"  {item.exec_bytes / (1 << 20):6.2f} MiB exec  {item.function_count:6d} funcs  "
              f"{item.guest_path}")

    print(f"\nTop {min(args.top, len(embedded))} APK-embedded arm64 .so files:")
    for item in embedded[:args.top]:
        mode = "compressed" if item.compressed else ("stored-4k" if item.page_aligned_4k else "stored-unaligned")
        print(f"  {item.file_bytes / (1 << 20):6.2f} MiB  [{mode:16s}]  {item.apk_guest_path}!/{item.entry_name}")

    if args.json_out is not None:
        args.json_out.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "counts": {
                "rewritable_total": len(rewritable),
                "system_libs": len(system_libs),
                "readonly_app_units": len(app_units),
                "apk_embedded_arm64": len(embedded),
            },
            "system_libs": [dataclasses.asdict(c) for c in system_libs[:args.top * 2]],
            "readonly_app_units": [dataclasses.asdict(c) for c in app_units[:args.top * 2]],
            "apk_embedded_arm64": [dataclasses.asdict(e) for e in embedded[:args.top * 2]],
        }
        args.json_out.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
