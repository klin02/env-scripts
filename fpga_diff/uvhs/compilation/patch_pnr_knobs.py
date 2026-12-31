#!/usr/bin/env python3
"""Opt-in UVHS PnR script patcher for both UVHS-1 (VU19P/U2.2) and UVHS-2 (VP1902/V1).

Applies evidence-backed acceleration knobs between `compile_fpga -genScriptOnly`
and `compile_fpga -runOnly` without modifying UVHS tool binaries:
  - Thread unlock: `vivadoMaxThread` in `globals.tcl` (UVHS-2) or `strategy.tcl` (UVHS-1),
    plus `report_drc` and Tcl wrapper unlocking bytecode 2-thread caps on both
    `::write_bitstream` (VU19P) and `::write_device_image` (VP1902).
  - Final checkpoint & route status: `dcp_dump=320` (adds `pnr_pre_wr_bit.dcp`)
    and `rpt_dump=192` (adds `pnr_route_status.rpt`). Automatically enabled when
    `--skip-post-bitstream-tcl` or `--fast-iter` emits `run_offline_signoff.tcl`.
  - Critical-path decoupling: optional `--skip-util` (single-threaded
    `report_utilization -packthru`), `--skip-post-bitstream-tcl`, and `--fast-iter`
    (also skips blocking `::UV_TIMER_NS::Main`), emitting `run_offline_signoff.tcl`
    for asynchronous supplementary Vivado signoff reports on `pnr_pre_wr_bit.dcp`.
  - Fail-closed external immutable DCP incremental PnR injection after `post_opt`
    (immune to `uvPnR::removeLastResult`, disables `eco_incremental` double-load).
"""
from __future__ import annotations

import argparse
import hashlib
import re
from pathlib import Path


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def fpga_slot_from_path(path: Path) -> str:
    m = re.search(r"/(B\d+)/(F\d+)/", path.resolve().as_posix(), re.I)
    return f"{m.group(1).lower()}.{m.group(2).lower()}" if m else ""


def upsert_marked_block(txt: str, start_marker: str, end_marker: str, block: str, anchor_pat: str, path: Path) -> str:
    block_pat = re.compile(re.escape(start_marker) + r".*?" + re.escape(end_marker) + r"\n?", re.S)
    if block_pat.search(txt):
        return block_pat.sub(lambda _: block, txt, count=1)
    if not re.search(anchor_pat, txt):
        raise SystemExit(f"FAIL-CLOSED: anchor pattern not found in {path}")
    return re.sub(anchor_pat, lambda m: m.group(1) + block, txt, count=1)


def patch_settings_text(
    txt: str,
    path: Path,
    max_threads: int,
    dump_pre_wr_bit: bool,
) -> str:
    if max_threads > 0:
        if not re.search(r"^\s*set\s+vivadoMaxThread\s+\d+", txt, re.M):
            raise SystemExit(f"FAIL-CLOSED: 'set vivadoMaxThread' not found in {path}")
        txt = re.sub(
            r"^(\s*set\s+vivadoMaxThread\s+)\d+",
            rf"\g<1>{max_threads}",
            txt,
            flags=re.M,
        )
    if dump_pre_wr_bit:
        if not re.search(r"^\s*set\s+dcp_dump\s+\d+", txt, re.M):
            raise SystemExit(f"FAIL-CLOSED: 'set dcp_dump' not found in {path}")
        if not re.search(r"^\s*set\s+rpt_dump\s+\d+", txt, re.M):
            raise SystemExit(f"FAIL-CLOSED: 'set rpt_dump' not found in {path}")
        txt = re.sub(r"^(\s*set\s+dcp_dump\s+)\d+", r"\g<1>320", txt, flags=re.M)
        txt = re.sub(r"^(\s*set\s+rpt_dump\s+)\d+", r"\g<1>192", txt, flags=re.M)
    return txt


def patch_strategy_timer_text(txt: str, skip_uv_timer: bool) -> str:
    if not skip_uv_timer or "UVHS_FAST_ITER_SKIP_UV_TIMER" in txt:
        return txt
    timer_pat = re.compile(
        r"if\s*\{\s*\[\s*catch\s*\{::UV_TIMER_NS::Main\}\s*msg\]\s*\}\s*\{[^}]*\}",
        re.S,
    )
    if not timer_pat.search(txt):
        return txt
    return timer_pat.sub(
        "# UVHS_FAST_ITER_SKIP_UV_TIMER: skipped in fast-iter mode; run run_offline_signoff.tcl for Vivado signoff reports\n"
        'puts "INFO: \\[UVHS_FAST_ITER\\] skipping blocking ::UV_TIMER_NS::Main"',
        txt,
        count=1,
    )


def patch_compile_text(
    txt: str,
    path: Path,
    bit_threads: int,
    skip_util: bool,
    skip_post_bitstream: bool,
    incr_dcp: Path | None,
    incr_mode: str,
    incr_sha256: str | None,
) -> str:
    if bit_threads > 0:
        txt = re.sub(
            r"(\s*set_param\s+general\.maxThreads\s+)\d+(\s*\n\s*report_drc\b)",
            rf"\g<1>{bit_threads}\g<2>",
            txt,
        )
        start_m = "# === FPGA_DIFF_BITSTREAM_THREADS_WRAPPER ==="
        end_m = "# === END FPGA_DIFF_BITSTREAM_THREADS_WRAPPER ==="
        wrapper = (
            f"{start_m}\n"
            "foreach _fd_img_cmd {::write_bitstream ::write_device_image} {\n"
            '    set _fd_orig "${_fd_img_cmd}_fpga_diff_orig"\n'
            "    if {[llength [info commands $_fd_orig]] == 0 && [llength [info commands $_fd_img_cmd]] > 0} {\n"
            "        rename $_fd_img_cmd $_fd_orig\n"
            "        proc $_fd_img_cmd {args} [string map [list @ORIG@ $_fd_orig @THR@ "
            f"{bit_threads}"
            " @CMD@ $_fd_img_cmd] {\n"
            "            set _prev_thr [get_param general.maxThreads]\n"
            "            set_param general.maxThreads @THR@\n"
            '            puts "INFO: \\[FPGA_DIFF_WBIT\\] @CMD@ maxThreads=@THR@ (was $_prev_thr)"\n'
            "            set _rc [catch {uplevel 1 [list @ORIG@ {*}$args]} _res _opts]\n"
            "            set_param general.maxThreads $_prev_thr\n"
            "            return -options $_opts $_res\n"
            "        }]\n"
            "    }\n"
            "}\n"
            f"{end_m}\n"
        )
        txt = upsert_marked_block(txt, start_m, end_m, wrapper, r"(set_part\s+\$xilinx_arch\s*\n)", path)

    if skip_util and "UVHS_PNR_SKIP_UTIL" not in txt:
        util_pat = r"(^[ \t]*)(report_utilization\s+-packthru\s+-file\s+\$bitstream_dir/\$\{curr_module\}_utilization\.rpt)"
        if re.search(util_pat, txt, re.M):
            txt = re.sub(
                util_pat,
                r'\1# UVHS_PNR_SKIP_UTIL: skipped single-threaded report_utilization -packthru\n'
                r'\1puts "INFO: \\[UVHS_PNR_SKIP_UTIL\\] skipping report_utilization -packthru"',
                txt,
                count=1,
                flags=re.M,
            )

    if skip_post_bitstream and "UVHS_FAST_ITER_SKIP_POSTBITSTREAM" not in txt:
        target = "uvPnR::runCustomizedTcl $postBitstream"
        if target not in txt:
            raise SystemExit(f"FAIL-CLOSED: '{target}' not found in {path}")
        txt = txt.replace(
            target,
            "# UVHS_FAST_ITER_SKIP_POSTBITSTREAM: skipped on critical path; run run_offline_signoff.tcl on pnr_pre_wr_bit.dcp\n"
            'puts "INFO: \\[UVHS_FAST_ITER\\] skipping blocking $postBitstream"',
            1,
        )

    if incr_dcp is not None:
        if not incr_dcp.is_file():
            raise SystemExit(f"FAIL-CLOSED: incremental anchor DCP not found: {incr_dcp}")
        actual_sha = sha256_file(incr_dcp)
        if incr_sha256 and actual_sha != incr_sha256:
            raise SystemExit(
                f"FAIL-CLOSED: anchor SHA-256 mismatch for {incr_dcp}: expected {incr_sha256}, got {actual_sha}"
            )
        start_m = "    # === FPGA_DIFF_EXTERNAL_INCR_INJECT ==="
        end_m = "    # === END FPGA_DIFF_EXTERNAL_INCR_INJECT ==="
        snippet = (
            f"{start_m}\n"
            "    # External read-only anchor injection after uvPnR::removeLastResult and opt_design\n"
            f'    set _fd_incr_dcp "{incr_dcp.resolve()}"\n'
            "    if {![file isfile $_fd_incr_dcp]} {\n"
            '        error "FAIL-CLOSED: incremental anchor missing at runtime: $_fd_incr_dcp"\n'
            "    }\n"
            f'    puts "INFO: \\[FPGA_DIFF_INCR\\] loading anchor=$_fd_incr_dcp sha256={actual_sha[:16]} directive={incr_mode}"\n'
            f"    read_checkpoint -incremental $_fd_incr_dcp -directive {incr_mode}\n"
            '    report_incremental_reuse -file [file join $bitstream_dir "${curr_module}_incr_reuse_pre_place.rpt"]\n'
            "    # Disable built-in uvaps eco_incremental branch to avoid double-loading local routed.dcp\n"
            '    set eco_incremental "off"\n'
            f"{end_m}\n"
        )
        txt = upsert_marked_block(
            txt, start_m, end_m, snippet, r'(    uvPnR::uv_power_opt_design\s+"post_opt"\s*\n)', path
        )

    return txt


def build_offline_signoff_tcl(max_threads: int) -> str:
    thr = max_threads if max_threads > 0 else 8
    return (
        "################################################################################\n"
        "# Asynchronous supplementary Vivado signoff reports on pnr_pre_wr_bit.dcp.\n"
        "# Note: runs standalone Vivado timing/DRC/CDC reports, not UVHS UV_TIMER_NS.\n"
        "# Usage: vivado -mode batch -source run_offline_signoff.tcl \\\n"
        "#        -tclargs <bitstream/pnr_pre_wr_bit.dcp> <out_dir>\n"
        "################################################################################\n"
        "if {[llength $::argv] < 2} {\n"
        '    error "Usage: run_offline_signoff.tcl <pnr_pre_wr_bit.dcp> <out_dir>"\n'
        "}\n"
        "set dcp_path [lindex $::argv 0]\n"
        "set out_dir  [lindex $::argv 1]\n"
        "file mkdir $out_dir\n"
        f"set_param general.maxThreads {thr}\n"
        "open_checkpoint $dcp_path\n"
        "report_timing_summary -delay_type min_max -report_unconstrained -max_paths 20 \\\n"
        "    -file [file join $out_dir offline_timing_summary.rpt]\n"
        "report_route_status -file [file join $out_dir offline_route_status.rpt]\n"
        "report_drc -ruledecks bitstream_checks -file [file join $out_dir offline_drc_bitstream.rpt]\n"
        "report_clock_interaction -delay_type min_max -significant_digits 3 \\\n"
        "    -file [file join $out_dir offline_clock_interaction.rpt]\n"
        "report_bus_skew -warn_on_violation -delay_type min_max -max_paths 100 \\\n"
        "    -file [file join $out_dir offline_bus_skew.rpt]\n"
        'puts "OFFLINE_SIGNOFF_OK dcp=$dcp_path out_dir=$out_dir"\n'
        "exit\n"
    )


def discover_strategy_dirs(args) -> list[Path]:
    if args.script_dir:
        sd = Path(args.script_dir)
        if not (sd / "strategy.tcl").is_file() or not (sd / "compile.tcl").is_file():
            raise SystemExit(f"FAIL-CLOSED: missing strategy.tcl or compile.tcl under {sd}")
        return [sd]
    pnr_dir = Path(args.pnr_dir)
    if not pnr_dir.is_dir():
        raise SystemExit(f"FAIL-CLOSED: PnR directory not found: {pnr_dir}")
    dirs = sorted({p.parent for p in pnr_dir.rglob("strategy.tcl") if (p.parent / "compile.tcl").is_file()})
    if not dirs:
        raise SystemExit(f"FAIL-CLOSED: no generated Strategy_* dirs found under {pnr_dir}")
    return dirs


def validate_threads(name: str, value: int) -> None:
    if value < 0 or value > 32:
        raise SystemExit(f"FAIL-CLOSED: {name} must be in [0, 32] (0=keep), got {value}")


def main() -> None:
    ap = argparse.ArgumentParser()
    grp = ap.add_mutually_exclusive_group(required=True)
    grp.add_argument("--pnr-dir", help="UVHS hw.dat/Compile/PnR root directory")
    grp.add_argument("--script-dir", help="Single generated Strategy_* directory")
    ap.add_argument("--max-threads", type=int, default=0, help="Override vivadoMaxThread (1..32; 0=keep)")
    ap.add_argument("--bit-threads", type=int, default=0, help="Unlock write_bitstream/write_device_image/report_drc threads (1..32; 0=keep)")
    ap.add_argument("--dump-pre-wr-bit", action="store_true", help="Set dcp_dump=320 and rpt_dump=192")
    ap.add_argument("--skip-util", action="store_true", help="Skip final report_utilization -packthru")
    ap.add_argument("--skip-post-bitstream-tcl", action="store_true", help="Skip blocking $postBitstream user Tcl (implies --dump-pre-wr-bit)")
    ap.add_argument("--fast-iter", action="store_true", help="Skip $postBitstream and ::UV_TIMER_NS::Main (implies --dump-pre-wr-bit)")
    ap.add_argument("--incr-dcp", default="", help="Path to read-only external anchor pre_wr_bit.dcp")
    ap.add_argument("--incr-mode", default="RuntimeOptimized", choices=["RuntimeOptimized", "TimingClosure", "Quick"])
    ap.add_argument("--incr-fpga", default="", help="Target FPGA slot (e.g. b0.f2) when --incr-dcp is used in multi-FPGA builds")
    ap.add_argument("--incr-sha256", default="", help="Optional expected SHA-256 of --incr-dcp")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    validate_threads("--max-threads", args.max_threads)
    validate_threads("--bit-threads", args.bit_threads)

    skip_post_bit = args.skip_post_bitstream_tcl or args.fast_iter
    skip_timer = args.fast_iter
    dump_pre_wr_bit = args.dump_pre_wr_bit or skip_post_bit or skip_timer
    incr_p = Path(args.incr_dcp) if args.incr_dcp else None
    incr_fpga = args.incr_fpga.strip().lower()

    sdirs = discover_strategy_dirs(args)
    slots = sorted({fpga_slot_from_path(sd) for sd in sdirs if fpga_slot_from_path(sd)})
    if incr_p is not None:
        if incr_fpga:
            if incr_fpga not in slots:
                raise SystemExit(f"FAIL-CLOSED: --incr-fpga '{incr_fpga}' not found among detected slots {slots}")
        elif len(slots) > 1:
            raise SystemExit(
                f"FAIL-CLOSED: multi-FPGA build ({slots}) requires --incr-fpga when --incr-dcp is set"
            )

    # Atomic fail-closed: compute ALL file mutations in memory before writing anything.
    pending_writes: dict[Path, str] = {}
    offline_scripts: list[Path] = []

    def current_text(p: Path) -> str:
        rp = p.resolve()
        return pending_writes[rp] if rp in pending_writes else rp.read_text(encoding="utf-8", errors="replace")

    for sd in sdirs:
        slot = fpga_slot_from_path(sd)
        use_incr = incr_p if (incr_p is not None and (not incr_fpga or slot == incr_fpga)) else None
        strat = sd / "strategy.tcl"
        glob_f = sd / "globals.tcl"
        settings_f = glob_f if glob_f.is_file() else strat
        comp = sd / "compile.tcl"

        s_orig = current_text(settings_f)
        s_new = patch_settings_text(s_orig, settings_f, args.max_threads, dump_pre_wr_bit)
        if s_new != s_orig:
            pending_writes[settings_f.resolve()] = s_new

        st_orig = current_text(strat)
        st_new = patch_strategy_timer_text(st_orig, skip_timer)
        if st_new != st_orig:
            pending_writes[strat.resolve()] = st_new

        c_orig = current_text(comp)
        c_new = patch_compile_text(
            c_orig,
            comp,
            args.bit_threads,
            args.skip_util,
            skip_post_bit,
            use_incr,
            args.incr_mode,
            args.incr_sha256 or None,
        )
        if c_new != c_orig:
            pending_writes[comp.resolve()] = c_new

        if skip_post_bit or skip_timer:
            offline_scripts.append(sd / "run_offline_signoff.tcl")

    if not args.dry_run:
        for rp, content in pending_writes.items():
            rp.write_text(content, encoding="utf-8")
        if offline_scripts:
            off_txt = build_offline_signoff_tcl(args.max_threads)
            for op in offline_scripts:
                op.write_text(off_txt, encoding="utf-8")

    print(
        f"PATCH_UVHS_PNR_OK dry_run={args.dry_run} strategies={len(sdirs)} "
        f"files_changed={len(pending_writes)} offline_scripts={len(offline_scripts)}"
    )


if __name__ == "__main__":
    main()
