#!/usr/bin/env python3
"""Fail when the CaptainDMA 75T sources drift from the 100T ones.

The 75T (xc7a75tfgg484-2) and the 100T (xc7a100tfgg484-1) are the same die in
the same package with the same pinout, so the 75T board is a copy of
CaptainDMA/100t484-1. Only names and the part differ. This script rebuilds the
75T copy from the 100T files and compares it byte for byte:

    python3 CaptainDMA/75t484_x1/check_100t_sync.py

Exit status is 1 on any difference, missing file or extra file. To port a
100T change, rerun with --write and review the diff; the 75T CDC checker hash
in the generator changes only if sim/cdc/check_cdc.tcl changes.
"""

import argparse
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
SOURCE = HERE.parent / "100t484-1"

# Applied in order to every copied 100T file and file name.
RENAMES = (
    ("pcileech_100t484_x1_captaindma_100t", "pcileech_75t484_x1_captaindma_75t"),
    ("pcileech_100t484_x1", "pcileech_75t484_x1"),
    ("xc7a100tfgg484-1", "xc7a75tfgg484-2"),
    ('"xc7a100t"', '"xc7a75t"'),  # IP DEVICE fields
    ("Top module for various 100T-484 x1", "Top module for various 75T-484 x1"),
    ("a routed CaptainDMA 100T checkpoint", "a routed CaptainDMA 75T checkpoint"),
    ("vivado_generate_project_captaindma_100t", "vivado_generate_project_captaindma_75t"),
)

# Copied trees and files. The 100T simulation benches are not copied: they
# test RTL that this check keeps identical.
TREES = ("src", "ip")
FILES = (
    "opt_design_post.tcl",
    "place_design_post.tcl",
    "vivado_build.tcl",
    "vivado_generate_project_captaindma_100t.tcl",
    "sim/cdc/check_cdc.tcl",
)


def rename(text: str) -> str:
    for old, new in RENAMES:
        text = text.replace(old, new)
    return text


def expected() -> dict:
    """75T relative path -> expected bytes."""
    paths = [p.relative_to(SOURCE) for t in TREES for p in (SOURCE / t).rglob("*")]
    paths += [Path(f) for f in FILES]
    out = {}
    for rel in paths:
        src = SOURCE / rel
        if src.is_dir():
            continue
        data = src.read_bytes()
        try:
            data = rename(data.decode("utf-8")).encode("utf-8")
        except UnicodeDecodeError:
            pass
        out[rename(str(rel))] = data
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description="Check the 75T copy of the 100T sources.")
    parser.add_argument(
        "--write", action="store_true", help="rewrite the 75T copy from the 100T"
    )
    args = parser.parse_args()
    want = expected()
    have = {
        str(p.relative_to(HERE))
        for t in TREES
        for p in (HERE / t).rglob("*")
        if p.is_file()
    }
    errors = []
    for rel in sorted(have - set(want)):
        if args.write:
            (HERE / rel).unlink()
        else:
            errors.append(f"extra 75T file with no 100T source: {rel}")
    for rel, data in sorted(want.items()):
        path = HERE / rel
        if path.is_file() and path.read_bytes() == data:
            continue
        if args.write:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            print(f"wrote {rel}")
        else:
            errors.append(
                f"{'differs from' if path.is_file() else 'missing, from'} 100T: {rel}"
            )
    for e in errors:
        print(f"SYNC_FAIL {e}")
    if errors:
        print(f"SYNC_FAIL {len(errors)}; run with --write to port the 100T files")
        return 1
    print(f"SYNC_OK {len(want)} files match CaptainDMA/100t484-1")
    return 0


if __name__ == "__main__":
    sys.exit(main())
