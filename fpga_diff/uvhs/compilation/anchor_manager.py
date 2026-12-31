#!/usr/bin/env python3
"""Star-topology golden anchor manager for incremental UVHS PnR checkpoints.

Stores immutable final-state `pre_wr_bit.dcp` checkpoints outside volatile UVHS
build trees, scoped per chip under:
  `<root>/build/incr-anchors/<design>/uvhs/<chip>/`
  - Golden gate: refuses anchors unless WNS >= 0, WHS >= 0, and DRC == 0.
  - Immutable storage (`chmod -R a-w`): immune to UVHS `removeLastResult`.
  - Per-chip `active` symlink and LRU retention (default keep=3) so multi-FPGA
    anchors (`b0.f0`, `b0.f2`, `b0.f3`) never overwrite or evict each other.
  - Fail-closed SHA-256 and Vivado version verification on `resolve`.
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import math
import os
import shutil
from pathlib import Path


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def set_readonly_tree(root: Path) -> None:
    for dirpath, _, filenames in os.walk(root):
        for fn in filenames:
            fp = Path(dirpath) / fn
            fp.chmod(fp.stat().st_mode & ~0o222)
    for dirpath, _, _ in os.walk(root, topdown=False):
        dp = Path(dirpath)
        dp.chmod(dp.stat().st_mode & ~0o222)


def make_writable_tree(root: Path) -> None:
    for dirpath, _, filenames in os.walk(root):
        dp = Path(dirpath)
        dp.chmod(dp.stat().st_mode | 0o200)
        for fn in filenames:
            fp = dp / fn
            fp.chmod(fp.stat().st_mode | 0o200)


def anchor_base(root: str, design: str, chip: str) -> Path:
    return Path(root) / "build" / "incr-anchors" / design / "uvhs" / chip.strip().lower()


def cmd_promote(args) -> None:
    if (
        not math.isfinite(args.wns)
        or not math.isfinite(args.whs)
        or args.wns < 0.0
        or args.whs < 0.0
        or args.drc_errors != 0
    ):
        raise SystemExit(
            f"FAIL-CLOSED: refusing non-golden anchor (WNS={args.wns}, WHS={args.whs}, "
            f"DRC={args.drc_errors}); require finite WNS >= 0, WHS >= 0, DRC == 0."
        )
    dcp_src = Path(args.dcp).resolve()
    if not dcp_src.is_file():
        raise SystemExit(f"FAIL-CLOSED: source DCP not found: {dcp_src}")

    chip = args.chip.strip().lower()
    base = anchor_base(args.root, args.design, chip)
    base.mkdir(parents=True, exist_ok=True)
    ts = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    anchor_id = f"{ts}_{args.tag}"
    dest = base / anchor_id
    dest.mkdir(parents=True, exist_ok=False)

    dcp_dst = dest / "pre_wr_bit.dcp"
    shutil.copy2(dcp_src, dcp_dst)
    dcp_sha = sha256_file(dcp_dst)

    meta = {
        "anchor_id": anchor_id,
        "created_at": datetime.datetime.now().astimezone().isoformat(),
        "design": args.design,
        "chip": chip,
        "vivado_version": args.vivado_version,
        "git_commit": args.git_commit,
        "wns_ns": args.wns,
        "whs_ns": args.whs,
        "drc_errors": args.drc_errors,
        "clb_pct": args.clb_pct,
        "dcp_relpath": "pre_wr_bit.dcp",
        "dcp_bytes": dcp_dst.stat().st_size,
        "dcp_sha256": dcp_sha,
    }
    (dest / "anchor.json").write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    set_readonly_tree(dest)

    active_link = base / "active"
    tmp_link = base / ".active.tmp"
    if tmp_link.exists() or tmp_link.is_symlink():
        tmp_link.unlink()
    tmp_link.symlink_to(anchor_id)
    tmp_link.replace(active_link)

    anchors = sorted(
        [d for d in base.iterdir() if d.is_dir() and not d.is_symlink() and (d / "anchor.json").is_file()],
        key=lambda p: p.name,
        reverse=True,
    )
    pruned = []
    for old in anchors[args.keep :]:
        if old.name == anchor_id:
            continue
        make_writable_tree(old)
        shutil.rmtree(old)
        pruned.append(old.name)

    print(json.dumps({"promoted": str(dest), "active": anchor_id, "sha256": dcp_sha, "pruned": pruned}, indent=2))


def cmd_resolve(args) -> None:
    base = anchor_base(args.root, args.design, args.chip)
    anchor_dir = (base / "active").resolve() if args.anchor == "active" else Path(args.anchor).resolve()
    meta_p = anchor_dir / "anchor.json"
    if not meta_p.is_file():
        raise SystemExit(f"FAIL-CLOSED: anchor metadata missing: {meta_p}")
    meta = json.loads(meta_p.read_text(encoding="utf-8"))
    if args.vivado_version and meta.get("vivado_version") != args.vivado_version:
        raise SystemExit(
            f"FAIL-CLOSED: Vivado version mismatch (anchor={meta.get('vivado_version')} vs {args.vivado_version})"
        )
    dcp_p = anchor_dir / meta["dcp_relpath"]
    if not dcp_p.is_file():
        raise SystemExit(f"FAIL-CLOSED: anchor DCP missing: {dcp_p}")
    actual_sha = sha256_file(dcp_p)
    if actual_sha != meta["dcp_sha256"]:
        raise SystemExit(
            f"FAIL-CLOSED: anchor SHA-256 mismatch (expected {meta['dcp_sha256']}, got {actual_sha})"
        )
    print(json.dumps({"anchor_dir": str(anchor_dir), "dcp": str(dcp_p), "sha256": actual_sha, "meta": meta}, indent=2))


def main() -> None:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_prom = sub.add_parser("promote")
    p_prom.add_argument("--root", required=True)
    p_prom.add_argument("--design", required=True)
    p_prom.add_argument("--chip", default="b0.f2")
    p_prom.add_argument("--tag", required=True)
    p_prom.add_argument("--dcp", required=True)
    p_prom.add_argument("--vivado-version", default="2024.2")
    p_prom.add_argument("--git-commit", default="unknown")
    p_prom.add_argument("--wns", type=float, required=True)
    p_prom.add_argument("--whs", type=float, required=True)
    p_prom.add_argument("--drc-errors", type=int, required=True)
    p_prom.add_argument("--clb-pct", type=float, default=0.0)
    p_prom.add_argument("--keep", type=int, default=3)

    p_res = sub.add_parser("resolve")
    p_res.add_argument("--root", required=True)
    p_res.add_argument("--design", required=True)
    p_res.add_argument("--chip", default="b0.f2")
    p_res.add_argument("--anchor", default="active")
    p_res.add_argument("--vivado-version", default="2024.2")

    args = ap.parse_args()
    if args.cmd == "promote":
        cmd_promote(args)
    else:
        cmd_resolve(args)


if __name__ == "__main__":
    main()
