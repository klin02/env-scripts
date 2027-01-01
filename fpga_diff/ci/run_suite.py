#!/usr/bin/env python3
"""Single-job multi-workload UVHS VP1902 board regression runner.

Zero third-party dependencies (Python 3 stdlib only).
Implements:
  - Fixed smoke + reproducible random sampling from pool
  - 4-state taxonomy: PASS, FAIL, SKIPPED, PREEMPTED
  - Shared-box board ownership check & CI-only safe preemption
  - Graceful SIGINT/SIGTERM handling for GitHub Actions cancel-in-progress
  - Markdown ($GITHUB_STEP_SUMMARY), JSON (results.json), and JUnit XML outputs
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import random
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Tuple


ALLOWED_SLOTS = {"b0.f2", "b0.f3"}
FORBIDDEN_SLOTS = {"b0.f0", "b0.f1", "b1.f0", "b1.f1"}
SLOT_DEFAULT_CLOCKS = {
    "b0.f3": "14 15 16 17",
    "b0.f2": "18 19 20 21",
}
STATUS_ICONS = {
    "PASS": "PASS",
    "FAIL": "FAIL",
    "SKIPPED": "SKIPPED",
    "PREEMPTED": "PREEMPTED",
}


@dataclass
class CaseSpec:
    name: str
    image: str
    mode: str = "diff"
    ref_mode: str = "fork"
    timeout_sec: int = 300
    ram_size: str = "128MB"
    max_instr: Optional[int] = None
    max_cycles: Optional[int] = None
    pass_regex: str = r"HIT GOOD TRAP"
    accept_exceed: bool = False
    enabled: bool = True
    skip_reason: str = ""
    group: str = "smoke"
    extra_args: List[str] = field(default_factory=list)


@dataclass
class CaseResult:
    name: str
    group: str
    mode: str
    status: str  # PASS | FAIL | SKIPPED | PREEMPTED
    duration_sec: float = 0.0
    rc: Optional[int] = None
    cycles: str = ""
    instr: str = ""
    ipc: str = ""
    note: str = ""
    log_file: str = ""
    nfs_log_file: str = ""


class PreemptSignal(Exception):
    def __init__(self, sig_name: str):
        super().__init__(sig_name)
        self.sig_name = sig_name


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def validate_board_slot(slot: str, allow_other: bool = False) -> Tuple[str, int, int]:
    norm = slot.strip().lower()
    m = re.fullmatch(r"b([0-9]+)\.f([0-9]+)", norm)
    if not m:
        raise ValueError(f"Invalid board slot '{slot}' (expected b<N>.f<M>)")
    if norm in FORBIDDEN_SLOTS:
        raise ValueError(f"REFUSED forbidden board slot '{norm}' (shared/occupied box guard)")
    if norm not in ALLOWED_SLOTS and not allow_other:
        raise ValueError(
            f"REFUSED non-whitelisted board slot '{norm}' (allowed: {', '.join(sorted(ALLOWED_SLOTS))})"
        )
    return norm, int(m.group(1)), int(m.group(2))


def parse_sample_count(raw: Optional[str]) -> Optional[int]:
    if raw is None or raw == "":
        return None
    norm = str(raw).strip().lower()
    if norm in ("all", "0"):
        return 0
    if norm == "none":
        return -1
    val = int(norm)
    return val


def build_ssh_opts(control_path: str, connect_timeout: int = 45) -> List[str]:
    return [
        "-o", "BatchMode=yes",
        "-o", f"ConnectTimeout={connect_timeout}",
        "-o", "ServerAliveInterval=15",
        "-o", "ServerAliveCountMax=4",
        "-o", "ControlMaster=auto",
        "-o", "ControlPersist=10m",
        "-o", f"ControlPath={control_path}",
    ]


def parse_fpga_status_line(query_output: str, board_slot: str) -> Optional[dict]:
    """Parse a target FPGA row from `query -fpgas -all` output."""
    target = board_slot.upper()
    for line in query_output.splitlines():
        fields = line.split()
        if len(fields) >= 6 and fields[2].upper() == target:
            is_free = bool(re.search(r"\blink\s+down\b", line, re.IGNORECASE)) and (
                fields[-2].lower() == "false" or bool(re.search(r"\bfalse\b", line, re.IGNORECASE))
            )
            return {"raw": line.strip(), "free": is_free}
    return None


def can_reclaim_slot(
    slot_info: Optional[dict],
    lock_data: Optional[dict],
    board_slot: str,
    remote_root: str,
    current_repo: str = "",
    current_design: str = "",
) -> Tuple[str, str]:
    """Return ('free'|'reclaim'|'blocked', reason).

    Cross-repo safety: only reclaim an occupied board when lock.owner == 'uvhs-ci'
    AND lock.repo == current_repo AND lock.design == current_design.
    """
    if slot_info is None:
        return "blocked", f"target FPGA {board_slot.upper()} not found in query -fpgas -all"
    if slot_info["free"]:
        return "free", "link down false"
    if not lock_data:
        return "blocked", f"{board_slot.upper()} occupied with no CI lock file: {slot_info['raw']}"
    if lock_data.get("owner") != "uvhs-ci":
        return "blocked", f"{board_slot.upper()} lock owner is not uvhs-ci ({lock_data.get('owner')})"
    lock_repo = str(lock_data.get("repo", "")).strip()
    if current_repo and lock_repo != current_repo:
        return (
            "blocked",
            f"{board_slot.upper()} lock repo mismatch ({lock_repo or '<missing>'} != {current_repo})",
        )
    if not current_repo and not lock_repo:
        return "blocked", f"{board_slot.upper()} lock missing repo ownership field"
    lock_design = str(lock_data.get("design", "")).strip()
    if current_design and lock_design != current_design:
        return (
            "blocked",
            f"{board_slot.upper()} lock design mismatch ({lock_design or '<missing>'} != {current_design})",
        )
    if not current_design and not lock_design:
        return "blocked", f"{board_slot.upper()} lock missing design ownership field"
    if str(lock_data.get("board_slot", "")).lower() != board_slot.lower():
        return "blocked", f"lock board_slot mismatch ({lock_data.get('board_slot')} != {board_slot})"
    rw = str(lock_data.get("runtime_work", ""))
    expected_prefix = remote_root.rstrip("/") + "/runtime/"
    if not rw.startswith(expected_prefix):
        return "blocked", f"lock runtime_work outside CI root ({rw})"
    return (
        "reclaim",
        f"matching CI lock repo={lock_repo} design={lock_design} run_id={lock_data.get('run_id')} runtime_work={rw}",
    )


def select_cases(
    suite: dict,
    seed: str,
    sample_count: Optional[int],
    only: Optional[List[str]],
    repeat_pool: int,
    inject_fail: bool,
    inject_skip: bool,
) -> List[CaseSpec]:
    def to_spec(item: dict, group: str) -> CaseSpec:
        return CaseSpec(
            name=item["name"],
            image=item["image"],
            mode=item.get("mode", "diff"),
            ref_mode=item.get("ref_mode", suite.get("ref_mode", "fork")),
            timeout_sec=int(item.get("timeout_sec", 300)),
            ram_size=item.get("ram_size", suite.get("ram_size", "128MB")),
            max_instr=int(item["max_instr"]) if item.get("max_instr") is not None else None,
            max_cycles=int(item["max_cycles"]) if item.get("max_cycles") is not None else None,
            pass_regex=item.get("pass_regex", r"HIT GOOD TRAP"),
            accept_exceed=bool(item.get("accept_exceed", False)),
            enabled=bool(item.get("enabled", True)),
            skip_reason=str(item.get("skip_reason", "")),
            group=group,
            extra_args=list(item.get("extra_args", [])),
        )

    smoke_specs = [to_spec(c, "smoke") for c in suite.get("smoke", [])]
    pool_specs = [to_spec(c, "pool") for c in suite.get("pool", [])]

    k = int(suite.get("sample_count", 0)) if sample_count is None else int(sample_count)
    rng = random.Random(seed)
    enabled_pool = [c for c in pool_specs if c.enabled]
    disabled_pool = [c for c in pool_specs if not c.enabled]

    if only:
        only_set = set(only)
        all_specs = smoke_specs + pool_specs
        selected = [c for c in all_specs if c.name in only_set]
    else:
        selected = list(smoke_specs)
        # k == 0 ("all") runs ALL enabled pool/SPEC cases; k > 0 samples k cases; k < 0 runs smoke only.
        if k == 0 and enabled_pool:
            chosen = list(enabled_pool)
        elif k > 0 and enabled_pool:
            chosen = rng.sample(enabled_pool, min(k, len(enabled_pool)))
        else:
            chosen = []
        for rep in range(max(1, repeat_pool)):
            for c in chosen:
                if repeat_pool > 1:
                    clone = CaseSpec(**{**asdict(c), "name": f"{c.name}-r{rep + 1}"})
                    selected.append(clone)
                else:
                    selected.append(c)
        selected.extend(disabled_pool)

    if inject_fail:
        base_img = smoke_specs[0].image if smoke_specs else ""
        fail_spec = CaseSpec(
            name="injected-fail",
            image=base_img,
            mode="diff",
            ref_mode=suite.get("ref_mode", "slow"),
            timeout_sec=120,
            ram_size=suite.get("ram_size", "128MB"),
            pass_regex="__CI_INJECTED_FAIL_SENTINEL__",
            enabled=True,
            group="drill",
        )
        # Insert BEFORE the last smoke case so we prove subsequent real cases still run!
        if len(selected) >= 2:
            selected.insert(1, fail_spec)
        else:
            selected.insert(0, fail_spec)

    if inject_skip:
        selected.append(
            CaseSpec(
                name="injected-skip",
                image="",
                mode="diff",
                enabled=False,
                skip_reason="injected skip drill (enabled=false)",
                group="drill",
            )
        )

    return selected


def parse_perf_metrics(text: str) -> Tuple[str, str, str]:
    cycles = ""
    instr = ""
    ipc = ""
    m = re.search(r"total guest instructions\s*=\s*([0-9,]+)", text, re.IGNORECASE)
    if m:
        instr = m.group(1).rstrip(",")
    m = re.search(r"\bcycles?\s*[:=]\s*([0-9,]+)", text, re.IGNORECASE)
    if m:
        cycles = m.group(1).rstrip(",")
    m = re.search(r"\bIPC\s*[:=]\s*([0-9]+(?:\.[0-9]+)?)", text, re.IGNORECASE)
    if m:
        ipc = m.group(1)
    if not cycles:
        m = re.search(r"cycleCnt\s*=\s*([0-9,]+)", text)
        if m:
            cycles = m.group(1).rstrip(",")
    if not instr:
        m = re.search(r"instrCnt\s*=\s*([0-9,]+)", text)
        if m:
            instr = m.group(1).rstrip(",")
    return cycles, instr, ipc


def classify_case_output(spec: CaseSpec, rc: int, text: str, timed_out: bool) -> Tuple[str, str]:
    if timed_out:
        return "FAIL", f"TIMEOUT after {spec.timeout_sec}s"
    if re.search(r"\bMISMATCH\b", text) or re.search(r"different at pc", text, re.IGNORECASE):
        return "FAIL", "DiffTest MISMATCH"
    if re.search(r"HIT BAD TRAP", text, re.IGNORECASE):
        return "FAIL", "HIT BAD TRAP"
    if re.search(r"HIT CRITICAL ERROR", text, re.IGNORECASE):
        return "FAIL", "HIT CRITICAL ERROR (double trap)"
    if re.search(r"FAILED at pc", text):
        return "FAIL", "FAILED at pc"
    if re.search(r"\bSTUCK\b", text):
        return "FAIL", "CPU STUCK"
    if re.search(
        r"ERROR:\s*(?:FPGA relay|relay daemon|C2H hardware)|relay (?:control lock|finish_stream lock)|unexpected stream handshake|Input/output error",
        text,
        re.IGNORECASE,
    ):
        return "FAIL", "Relay/GBus transport error"
    if re.search(r"RefForkLocalFailure|REF trusted checkpoint failed", text):
        return "FAIL", "RefFork failure"
    pass_hit = bool(re.search(spec.pass_regex, text, re.IGNORECASE))
    exceed_hit = bool(re.search(r"EXCEEDING INSTR LIMIT", text, re.IGNORECASE))
    if rc == 0 and pass_hit:
        return "PASS", ""
    if rc == 1 and spec.accept_exceed and exceed_hit and pass_hit:
        if spec.mode != "no-diff" and spec.ref_mode == "fork" and not re.search(r"RefForkSummary\s+MATCH\b", text):
            return "FAIL", "EXCEEDING INSTR LIMIT without RefForkSummary MATCH"
        return "PASS", "EXCEEDING INSTR LIMIT (accepted)"
    if rc == 0 and not pass_hit:
        return "FAIL", f"missing pass marker ({spec.pass_regex})"
    return "FAIL", f"rc={rc}" + ("" if pass_hit else f", missing pass marker ({spec.pass_regex})")


def detect_local_ip(remote_ip_or_host: str) -> str:
    try:
        ip = socket.gethostbyname(remote_ip_or_host)
    except OSError:
        ip = "172.38.11.64"
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        sock.connect((ip, 22))
        return sock.getsockname()[0]
    finally:
        sock.close()


def pick_free_port(preferred: int) -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("0.0.0.0", preferred))
            return preferred
        except OSError:
            s.bind(("0.0.0.0", 0))
            return s.getsockname()[1]


def extract_failure_tail(log_path: str, max_lines: int = 60, max_bytes: int = 16384) -> str:
    if not log_path:
        return ""
    p = Path(log_path)
    if not p.is_file():
        return ""
    try:
        with p.open("rb") as fh:
            fh.seek(0, os.SEEK_END)
            size = fh.tell()
            fh.seek(max(0, size - max_bytes), os.SEEK_SET)
            raw = fh.read().decode("utf-8", errors="replace")
    except OSError:
        return ""
    lines = raw.splitlines()
    return "\n".join(lines[-max_lines:])


def copy_file_atomic(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(f".{dst.name}.tmp.{os.getpid()}")
    shutil.copy2(src, tmp)
    tmp.replace(dst)


def prune_old_run_dirs(design_log_root: Path, keep: int, current_run_id: str) -> None:
    if keep <= 0 or not design_log_root.is_dir():
        return
    try:
        dirs = [d for d in design_log_root.iterdir() if d.is_dir() and d.name != current_run_id]
        dirs.sort(key=lambda d: d.stat().st_mtime, reverse=True)
        for old in dirs[max(0, keep - 1):]:
            shutil.rmtree(old, ignore_errors=True)
    except OSError as exc:
        print(f"WARN: failed to prune old NFS run logs in {design_log_root}: {exc}", flush=True)


def sync_outputs_to_nfs(out_dir: Path, nfs_log_dir: Optional[Path]) -> None:
    if nfs_log_dir is None:
        return
    for name in ("results.json", "junit.xml", "summary.md"):
        src = out_dir / name
        if src.is_file():
            try:
                copy_file_atomic(src, nfs_log_dir / name)
            except OSError as exc:
                print(f"WARN: failed to sync {name} to {nfs_log_dir}: {exc}", flush=True)


def write_outputs(
    out_dir: Path,
    meta: dict,
    results: List[CaseResult],
    summary_path: Optional[str],
    nfs_log_dir: Optional[Path] = None,
) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    counts = {"PASS": 0, "FAIL": 0, "SKIPPED": 0, "PREEMPTED": 0}
    for r in results:
        counts[r.status] = counts.get(r.status, 0) + 1

    payload = {
        "meta": meta,
        "counts": counts,
        "results": [asdict(r) for r in results],
    }
    res_tmp = out_dir / "results.json.tmp"
    res_tmp.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
    res_tmp.replace(out_dir / "results.json")

    # JUnit XML: SKIPPED and PREEMPTED emit <skipped/> so reporters never treat them as FAIL.
    suite_el = ET.Element(
        "testsuite",
        name=f"uvhs-{meta.get('design', 'nutshell')}-{meta.get('board_slot', 'b0.f3')}",
        tests=str(len(results)),
        failures=str(counts["FAIL"]),
        skipped=str(counts["SKIPPED"] + counts["PREEMPTED"]),
        time=f"{sum(r.duration_sec for r in results):.2f}",
    )
    for r in results:
        tc = ET.SubElement(
            suite_el,
            "testcase",
            classname=f"uvhs.{meta.get('design', 'nutshell')}.{r.group}",
            name=r.name,
            time=f"{r.duration_sec:.2f}",
        )
        if r.status == "FAIL":
            fail = ET.SubElement(tc, "failure", message=r.note or "FAIL")
            fail.text = f"rc={r.rc} log={r.log_file}\n{r.note}"
        elif r.status in ("SKIPPED", "PREEMPTED"):
            ET.SubElement(tc, "skipped", message=f"{r.status}: {r.note}")
    tree = ET.ElementTree(suite_el)
    junit_tmp = out_dir / "junit.xml.tmp"
    tree.write(junit_tmp, encoding="utf-8", xml_declaration=True)
    junit_tmp.replace(out_dir / "junit.xml")

    lines = [
        f"## UVHS Board Regression ({meta.get('design', 'nutshell')}) — `{meta.get('overall_status', 'UNKNOWN')}`",
        "",
        f"- **Bundle**: `{meta.get('bundle_id', '')}` (design `{meta.get('design_sha', '')[:12]}`, env-scripts `{meta.get('env_scripts_sha', '')[:12]}`)",
        f"- **Board Slot**: `{meta.get('board_slot', '')}` | **Runner Host**: `{meta.get('host', '')}` | **Seed**: `{meta.get('seed', '')}` | **Run ID**: `{meta.get('run_id', '')}`",
        f"- **Counts**: PASS={counts['PASS']} | FAIL={counts['FAIL']} | SKIPPED={counts['SKIPPED']} | PREEMPTED={counts['PREEMPTED']}",
        f"- **Board Post-Check**: `{meta.get('post_board_state', 'n/a')}`",
    ]
    if meta.get("nfs_log_dir"):
        lines.append(f"- **NFS Persistent Logs**: `{meta['nfs_log_dir']}`")
    if meta.get("blocked_reason"):
        lines.append(f"- **BLOCKED Reason**: {meta['blocked_reason']}")
    lines.extend([
        "",
        "| Case | Group | Mode | Status | Duration | Cycles | Instr | IPC | Note / Log |",
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ])
    for r in results:
        note = r.note.replace("|", "\\|")
        log_ref = r.nfs_log_file or (os.path.basename(r.log_file) if r.log_file else "")
        log_part = f"`{log_ref}`" if log_ref else ""
        detail = " — ".join(x for x in (note, log_part) if x)
        lines.append(
            f"| `{r.name}` | {r.group} | {r.mode} | **{STATUS_ICONS.get(r.status, r.status)}** | "
            f"{r.duration_sec:.1f}s | {r.cycles or '-'} | {r.instr or '-'} | {r.ipc or '-'} | {detail or '-'} |"
        )
    failed_cases = [r for r in results if r.status == "FAIL"]
    if failed_cases:
        lines.extend(["", "### Failure Details", ""])
        for r in failed_cases:
            log_ref = r.nfs_log_file or r.log_file or "n/a"
            lines.append(f"- **`{r.name}`**: {r.note or 'FAIL'} | log: `{log_ref}`")
            tail_text = extract_failure_tail(r.nfs_log_file or r.log_file, max_lines=30, max_bytes=4096)
            if tail_text:
                lines.extend([
                    f"<details><summary>Last lines of <code>{r.name}</code></summary>",
                    "",
                    "```text",
                    tail_text,
                    "```",
                    "</details>",
                ])
    lines.append("")
    md = "\n".join(lines) + "\n"
    (out_dir / "summary.md").write_text(md, encoding="utf-8")
    sync_outputs_to_nfs(out_dir, nfs_log_dir)
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as fh:
            fh.write(md)


class BoardRunner:
    def __init__(self, args: argparse.Namespace):
        self.args = args
        self.board_slot, self.gbus_board, self.gbus_fpga = validate_board_slot(
            args.board_slot, allow_other=args.allow_other_slot
        )
        self.global_clocks = args.global_clocks.strip() or SLOT_DEFAULT_CLOCKS.get(self.board_slot, "14 15 16 17")
        self.repo = (args.repo or os.environ.get("GITHUB_REPOSITORY", "")).strip() or f"local/{args.design}"
        self.ssh_opts = build_ssh_opts(args.ssh_control_path)
        self.remote_host = args.remote_host
        self.remote_root = args.remote_root.rstrip("/")
        self.lock_path = f"{self.remote_root}/locks/{self.board_slot}.json"
        self.run_id = args.run_id or f"{dt.datetime.now(dt.timezone.utc).strftime('%Y%m%dT%H%M%SZ')}-{socket.gethostname().split('.')[0]}-{os.getpid()}"
        self.cpu = ""
        self.env_scripts_home = f"{self.remote_root}/runtime/{self.run_id}"
        self.remote_scripts_dir = f"{self.env_scripts_home}/scripts/fpga_diff"
        self.prj_name = ""
        self.runtime_work = ""
        self.bootrom_bin = ""
        self.flash_instance = ""
        self.pass_flash_to_host = True
        self.hard_recover_on_fail = False
        self.reset_between_cases = False
        self.suite_host_args: List[str] = []
        self.lock_acquired = False
        self.runtime_started = False
        self.preempted_sig: Optional[str] = None
        self.active_proc: Optional[subprocess.Popen] = None
        self.out_dir = Path(args.out_dir)
        self.logs_dir = self.out_dir / "logs"
        self.logs_dir.mkdir(parents=True, exist_ok=True)
        self.nfs_log_dir: Optional[Path] = None
        if args.nfs_log_root and not args.dry_run:
            self.nfs_log_dir = Path(args.nfs_log_root) / args.design / self.run_id
        self.results: List[CaseResult] = []
        self.meta: dict = {}

    def persist_case_logs(self, res: CaseResult) -> None:
        if self.nfs_log_dir is None or not res.log_file:
            return
        src_log = Path(res.log_file)
        dst_logs = self.nfs_log_dir / "logs"
        try:
            if src_log.is_file():
                dst_log = dst_logs / src_log.name
                copy_file_atomic(src_log, dst_log)
                res.nfs_log_file = str(dst_log)
            relay_src = src_log.with_suffix(".relay.log")
            if relay_src.is_file():
                copy_file_atomic(relay_src, dst_logs / relay_src.name)
        except OSError as exc:
            print(f"WARN: failed to persist logs for {res.name} to {dst_logs}: {exc}", flush=True)

    def ssh(self, cmd: str, timeout: int = 120, check: bool = True) -> subprocess.CompletedProcess:
        full = ["ssh", *self.ssh_opts, self.remote_host, cmd]
        proc = subprocess.run(full, text=True, capture_output=True, timeout=timeout)
        if check and proc.returncode != 0:
            raise RuntimeError(
                f"SSH failed (rc={proc.returncode}): {cmd[:120]}\nstdout: {proc.stdout[-800:]}\nstderr: {proc.stderr[-800:]}"
            )
        return proc

    def query_fpgas(self) -> str:
        tmp_work = f"{self.remote_root}/logs/query-{self.run_id}-{int(time.time() * 1000)}"
        script = (
            f"source {shlex.quote(self.args.relay_env_script)} >/dev/null 2>&1; "
            f"mkdir -p {shlex.quote(tmp_work)}; "
            f"printf 'query -fpgas -all\\nexit\\n' > {shlex.quote(tmp_work)}/q.tcl; "
            f"uvhs2_shell -t runtime -device V1 -work {shlex.quote(tmp_work)} -script {shlex.quote(tmp_work)}/q.tcl 2>&1; "
            f"rc=$?; rm -rf {shlex.quote(tmp_work)}; exit $rc"
        )
        proc = self.ssh(script, timeout=90, check=False)
        return proc.stdout + "\n" + proc.stderr

    def read_lock(self) -> Optional[dict]:
        proc = self.ssh(f"cat {shlex.quote(self.lock_path)} 2>/dev/null || true", timeout=60, check=False)
        txt = proc.stdout.strip()
        if not txt:
            return None
        try:
            return json.loads(txt)
        except json.JSONDecodeError:
            return {"owner": "corrupt", "raw": txt[:200]}

    def write_lock(self, bundle_id: str) -> None:
        data = {
            "owner": "uvhs-ci",
            "repo": self.repo,
            "run_id": self.run_id,
            "host": socket.gethostname(),
            "design": self.args.design,
            "bundle_id": bundle_id,
            "board_slot": self.board_slot,
            "global_clocks": self.global_clocks,
            "runtime_work": self.runtime_work,
            "started_at": utc_now_iso(),
        }
        encoded = json.dumps(data, indent=2)
        cmd = (
            f"tmp={shlex.quote(self.lock_path + '.tmp.' + str(os.getpid()))}; "
            f"cat > \"$tmp\" <<'EOF'\n{encoded}\nEOF\n"
            f"mv -f \"$tmp\" {shlex.quote(self.lock_path)}"
        )
        self.ssh(cmd, timeout=60)
        self.lock_acquired = True

    def release_lock(self) -> None:
        if not self.lock_acquired:
            return
        cmd = (
            f"python - {shlex.quote(self.lock_path)} {shlex.quote(self.run_id)} <<'PY'\n"
            "import json, os, sys\n"
            "p, rid = sys.argv[1], sys.argv[2]\n"
            "if os.path.isfile(p):\n"
            "    try:\n"
            "        d = json.load(open(p))\n"
            "    except Exception:\n"
            "        d = {}\n"
            "    if d.get('run_id') == rid:\n"
            "        os.remove(p)\n"
            "PY"
        )
        self.ssh(cmd, timeout=60, check=False)
        self.lock_acquired = False

    def stop_runtime_work(self, runtime_work: str, timeout: int = 90) -> None:
        """Gracefully halt SoC and stop a CI-owned runtime-work session."""
        # Prefer per-run synced scripts inside <env_scripts_home>/scripts/fpga_diff; fall back to legacy shared path.
        run_root = str(Path(runtime_work).parent.parent)
        per_run_scripts = f"{run_root}/scripts/fpga_diff"
        legacy_scripts = f"{self.remote_root}/scripts/fpga_diff"
        cmd = f"""
set -u
rw={shlex.quote(runtime_work)}
rs={shlex.quote(per_run_scripts + '/uvhs/runtime/runtime_session.sh')}
if [[ ! -f "$rs" ]]; then
  rs={shlex.quote(legacy_scripts + '/uvhs/runtime/runtime_session.sh')}
fi
pidf="$rw/uv_shell.pid"
readyf="$rw/uv_shell.ready"
cmdf="$rw/command.tcl"
if [[ -f "$pidf" ]]; then
  if bash "$rs" check "$pidf" "$readyf" >/dev/null 2>&1; then
    bash "$rs" enqueue "$cmdf" 30 halt_soc >/dev/null 2>&1 || true
    bash "$rs" enqueue "$cmdf" 30 stop >/dev/null 2>&1 || true
    bash "$rs" wait "$pidf" "$readyf" "$cmdf" {timeout} >/dev/null 2>&1 || true
  fi
  if [[ -f "$pidf" ]]; then
    old_pid=$(cat "$pidf" 2>/dev/null || true)
    if [[ "$old_pid" =~ ^[0-9]+$ ]] && kill -0 "$old_pid" 2>/dev/null; then
      if tr '\\0' ' ' < "/proc/$old_pid/cmdline" 2>/dev/null | grep -Fq "$rw"; then
        kill -TERM "$old_pid" 2>/dev/null || true
        for _ in $(seq 1 20); do
          kill -0 "$old_pid" 2>/dev/null || break
          sleep 0.5
        done
        kill -KILL "$old_pid" 2>/dev/null || true
      fi
    fi
  fi
fi
"""
        self.ssh(cmd, timeout=timeout + 45, check=False)

    def sync_runtime_scripts(self) -> None:
        env_dir = Path(self.args.env_scripts_dir) / "fpga_diff"
        ssh_str = "ssh " + " ".join(shlex.quote(x) for x in self.ssh_opts)
        remote_dir = self.remote_scripts_dir
        self.ssh(f"mkdir -p {shlex.quote(remote_dir)}", timeout=60)
        cmd = [
            "rsync", "-a", "--delete",
            "-e", ssh_str,
            str(env_dir / "Makefile"),
            str(env_dir / "uvhs"),
            str(env_dir / "vivado"),
            str(env_dir / "tools"),
            f"{self.remote_host}:{remote_dir}/",
        ]
        subprocess.run(cmd, check=True, timeout=180)

    def remote_make(
        self,
        target: str,
        bundle_id: str,
        timeout: int = 300,
        extra_vars: Optional[Dict[str, str]] = None,
    ) -> subprocess.CompletedProcess:
        db_path = f"{self.remote_root}/artifacts/{self.args.design}/{bundle_id}/hw.dat"
        scripts_dir = self.remote_scripts_dir
        extra_str = ""
        if extra_vars:
            extra_str = " ".join(f"{k}={shlex.quote(v)}" for k, v in extra_vars.items()) + " "
        cmd = (
            f"source {shlex.quote(self.args.relay_env_script)} >/dev/null 2>&1; "
            f"make -C {shlex.quote(scripts_dir)} {target} "
            f"ENV_SCRIPTS_HOME={shlex.quote(self.env_scripts_home)} "
            f"FPGA_BACKEND=uvhs UVHS_PLATFORM=V1 CPU={shlex.quote(self.cpu)} "
            f"NO_DIFF=0 DIFFTEST_HOSTIF=GBUS "
            f"UVHS_KEEP_FPGAS={shlex.quote(self.board_slot)} "
            f"UVHS_RUNTIME_TO={shlex.quote(self.board_slot)} "
            f"UVHS_V1_GLOBAL_CLOCKS={shlex.quote(self.global_clocks)} "
            f"UVHS_RUNTIME_DB={shlex.quote(db_path)} "
            f"{extra_str}"
            f"SUFFIX=ci 2>&1"
        )
        return self.ssh(cmd, timeout=timeout, check=True)

    def stage_and_flash_bootrom(self, bundle_id: str) -> None:
        if not self.bootrom_bin:
            return
        local_path = Path(self.bootrom_bin)
        if not local_path.is_file():
            raise RuntimeError(f"Bootrom image not found: {local_path}")
        remote_bootrom = f"{self.env_scripts_home}/{local_path.name}"
        ssh_str = "ssh " + " ".join(shlex.quote(x) for x in self.ssh_opts)
        self.ssh(f"mkdir -p {shlex.quote(self.env_scripts_home)}", timeout=60)
        subprocess.run(
            ["rsync", "-az", "-e", ssh_str, str(local_path), f"{self.remote_host}:{remote_bootrom}"],
            check=True,
            timeout=120,
        )
        uv_log = f"{self.runtime_work}/uv_shell.log"
        marker = f"generalBus flash full readback passed: {remote_bootrom}"
        before_cnt = int(
            (
                self.ssh(
                    f"grep -Fc {shlex.quote(marker)} {shlex.quote(uv_log)} 2>/dev/null || true",
                    timeout=30,
                    check=False,
                ).stdout.strip()
                or "0"
            )
        )
        extra_vars = {"WORKLOAD": remote_bootrom}
        if self.flash_instance:
            extra_vars["UVHS_FLASH_INSTANCE"] = self.flash_instance
        print(
            f"INFO: flashing bootrom {local_path.name} (instance={self.flash_instance or 'auto'})",
            flush=True,
        )
        self.remote_make("uvhs_write_flash", bundle_id, timeout=120, extra_vars=extra_vars)
        after_cnt = int(
            (
                self.ssh(
                    f"grep -Fc {shlex.quote(marker)} {shlex.quote(uv_log)} 2>/dev/null || true",
                    timeout=30,
                    check=False,
                ).stdout.strip()
                or "0"
            )
        )
        if after_cnt <= before_cnt:
            tail = self.ssh(f"tail -n 40 {shlex.quote(uv_log)} 2>/dev/null || true", timeout=30, check=False).stdout
            raise RuntimeError(f"Missing flash readback confirmation for {remote_bootrom}\n{tail}")
        print(f"INFO: flash readback verified for {local_path.name}", flush=True)

    def resolve_bundle(self) -> Tuple[str, Path, dict]:
        design_dir = Path(self.args.nfs_bundle_root) / self.args.design
        if self.args.bundle_id == "latest":
            latest_remote = self.ssh(
                f"cat {shlex.quote(self.remote_root + '/artifacts/' + self.args.design + '/latest.json')}",
                timeout=60,
            ).stdout
            manifest = json.loads(latest_remote)
            bundle_id = manifest["bundle_id"]
        else:
            bundle_id = self.args.bundle_id
            raw = self.ssh(
                f"cat {shlex.quote(self.remote_root + '/artifacts/' + self.args.design + '/' + bundle_id + '/manifest.json')}",
                timeout=60,
            ).stdout
            manifest = json.loads(raw)

        nfs_bundle = design_dir / bundle_id
        if not (nfs_bundle / "fpga-host").is_file():
            raise RuntimeError(f"Missing fpga-host in NFS bundle: {nfs_bundle}")
        if not (nfs_bundle / "riscv64-nemu-interpreter-so").is_file():
            raise RuntimeError(f"Missing riscv64-nemu-interpreter-so in NFS bundle: {nfs_bundle}")
        return bundle_id, nfs_bundle, manifest

    def run_case(self, spec: CaseSpec, nfs_bundle: Path, listen_ip: str) -> CaseResult:
        if not spec.enabled:
            return CaseResult(
                name=spec.name,
                group=spec.group,
                mode=spec.mode,
                status="SKIPPED",
                note=spec.skip_reason or "enabled=false",
            )
        if self.preempted_sig:
            return CaseResult(
                name=spec.name,
                group=spec.group,
                mode=spec.mode,
                status="PREEMPTED",
                note=f"preempted by {self.preempted_sig}",
            )

        port = pick_free_port(self.args.relay_port)
        fpga_host = str(nfs_bundle / "fpga-host")
        nemu_so = str(nfs_bundle / "riscv64-nemu-interpreter-so")
        log_path = self.logs_dir / f"{spec.name}.log"
        relay_log_save = self.logs_dir / f"{spec.name}.relay.log"
        host_env_sh = str(Path(self.args.env_scripts_dir) / "fpga_diff" / "tools" / "relay" / "host_env.sh")

        fpga_cmd = [fpga_host, "-i", spec.image, "--ram-size", spec.ram_size]
        if self.bootrom_bin and self.pass_flash_to_host:
            fpga_cmd.extend(["-F", self.bootrom_bin])
        fpga_cmd.extend(self.suite_host_args)
        if spec.mode == "no-diff":
            fpga_cmd.append("--no-diff")
        else:
            fpga_cmd.extend(["--diff", nemu_so, "--ref-mode", spec.ref_mode])
        if spec.max_instr is not None:
            fpga_cmd.extend(["--max-instr", str(spec.max_instr)])
        if spec.max_cycles is not None:
            fpga_cmd.extend(["--max-cycles", str(spec.max_cycles)])
        fpga_cmd.extend(spec.extra_args)

        quoted_fpga = "stdbuf -o0 -e0 " + " ".join(shlex.quote(x) for x in fpga_cmd)
        # Note: forward INT/TERM to fpga-host child so relay trap always cleans up!
        bash_script = f"""
set -uo pipefail
child=
on_sig() {{
  if [[ -n "$child" ]] && kill -0 "$child" 2>/dev/null; then
    kill -INT "$child" 2>/dev/null || true
    for _ in $(seq 1 30); do
      kill -0 "$child" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL "$child" 2>/dev/null || true
  fi
  exit 130
}}
trap on_sig INT TERM HUP
eval "$(DIFFTEST_HOSTIF=GBUS \\
  FPGA_RELAY_BOARD={shlex.quote(self.remote_host)} \\
  FPGA_RELAY_DAEMON={shlex.quote(self.args.relay_bin)} \\
  FPGA_RELAY_LISTEN={shlex.quote(listen_ip)} \\
  FPGA_RELAY_PORT={shlex.quote(str(port))} \\
  FPGA_RELAY_SSH_TIMEOUT=60 \\
  GBUS_HOST=127.0.0.1 \\
  GBUS_BOARD={self.gbus_board} \\
  GBUS_FPGA={self.gbus_fpga} \\
  bash {shlex.quote(host_env_sh)})"
relay_rc=$?
if [[ $relay_rc -ne 0 ]]; then
  echo "ERROR: FPGA relay host_env failed (rc=$relay_rc)"
  exit $relay_rc
fi
cleanup_all() {{
  if [[ -n "${{FPGA_RELAY_LOG:-}}" && -f "${{FPGA_RELAY_LOG:-}}" ]]; then
    cp -f "$FPGA_RELAY_LOG" {shlex.quote(str(relay_log_save))} 2>/dev/null || true
  fi
  eval "${{FPGA_HOST_CLEANUP_CMD:-:}}" >/dev/null 2>&1 || true
}}
trap cleanup_all EXIT
{quoted_fpga} &
child=$!
wait "$child"
rc=$?
child=
exit $rc
"""
        t0 = time.monotonic()
        timed_out = False
        rc: Optional[int] = None
        output_text = ""

        with open(log_path, "w", encoding="utf-8", errors="replace") as log_fh:
            self.active_proc = subprocess.Popen(
                ["bash", "-c", bash_script],
                stdout=log_fh,
                stderr=subprocess.STDOUT,
                start_new_session=True,
                text=True,
            )
            try:
                rc = self.active_proc.wait(timeout=spec.timeout_sec)
            except subprocess.TimeoutExpired:
                timed_out = True
                try:
                    os.killpg(self.active_proc.pid, signal.SIGINT)
                    self.active_proc.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    os.killpg(self.active_proc.pid, signal.SIGKILL)
                    self.active_proc.wait(timeout=5)
                rc = self.active_proc.returncode
            except PreemptSignal as exc:
                self.preempted_sig = exc.sig_name
                try:
                    os.killpg(self.active_proc.pid, signal.SIGINT)
                    self.active_proc.wait(timeout=1.0)
                except Exception:
                    try:
                        os.killpg(self.active_proc.pid, signal.SIGKILL)
                        self.active_proc.wait(timeout=1.0)
                    except Exception:
                        pass
                return CaseResult(
                    name=spec.name,
                    group=spec.group,
                    mode=spec.mode,
                    status="PREEMPTED",
                    duration_sec=time.monotonic() - t0,
                    rc=self.active_proc.returncode,
                    note=f"preempted by {exc.sig_name}",
                    log_file=str(log_path),
                )
            finally:
                self.active_proc = None

        duration = time.monotonic() - t0
        if self.preempted_sig:
            return CaseResult(
                name=spec.name,
                group=spec.group,
                mode=spec.mode,
                status="PREEMPTED",
                duration_sec=duration,
                rc=rc,
                note=f"preempted by {self.preempted_sig}",
                log_file=str(log_path),
            )

        output_text = log_path.read_text(encoding="utf-8", errors="replace")
        status, note = classify_case_output(spec, rc or 0, output_text, timed_out)
        cycles, instr, ipc = parse_perf_metrics(output_text)
        return CaseResult(
            name=spec.name,
            group=spec.group,
            mode=spec.mode,
            status=status,
            duration_sec=duration,
            rc=rc,
            cycles=cycles,
            instr=instr,
            ipc=ipc,
            note=note,
            log_file=str(log_path),
        )

    def recover_after_fail(self, bundle_id: str, hard_recover: bool) -> None:
        if hard_recover:
            print("INFO: hard recovery (uvhs_runtime_stop + uvhs_write_bitstream + bootrom flash)...", flush=True)
            self.stop_runtime_work(self.runtime_work, timeout=60)
            self.runtime_started = False
            self.remote_make("uvhs_write_bitstream", bundle_id, timeout=300)
            self.runtime_started = True
            self.stage_and_flash_bootrom(bundle_id)
            self.remote_make("uvhs_runtime_status", bundle_id, timeout=60)
        else:
            print("INFO: soft recovery (uvhs_halt_soc + uvhs_reset_cpu)...", flush=True)
            self.remote_make("uvhs_halt_soc", bundle_id, timeout=60)
            self.remote_make("uvhs_reset_cpu", bundle_id, timeout=60)

    def run(self) -> int:
        suite = json.loads(Path(self.args.suite).read_text(encoding="utf-8"))
        self.cpu = suite.get("cpu", self.args.design)
        self.prj_name = f"fpga_uvhs_{self.cpu}-ci"
        self.runtime_work = f"{self.env_scripts_home}/{self.prj_name}/runtime-work"
        self.bootrom_bin = (self.args.bootrom_bin or str(suite.get("bootrom_bin", ""))).strip()
        self.flash_instance = (self.args.flash_instance or str(suite.get("flash_instance", ""))).strip()
        self.pass_flash_to_host = bool(suite.get("pass_flash_to_host", True))
        self.hard_recover_on_fail = bool(suite.get("hard_recover_on_fail", False))
        self.reset_between_cases = bool(suite.get("reset_between_cases", False))
        self.suite_host_args = list(suite.get("host_args", []))

        # Register signal handlers for preemption.
        def _handle_sig(signum, _frame):
            name = signal.Signals(signum).name
            self.preempted_sig = name
            raise PreemptSignal(name)

        signal.signal(signal.SIGINT, _handle_sig)
        signal.signal(signal.SIGTERM, _handle_sig)

        seed = self.args.seed or f"{dt.datetime.now(dt.timezone.utc).strftime('%Y%m%d')}-manual"
        only = [x.strip() for x in self.args.only.split(",") if x.strip()] if self.args.only else None
        cases = select_cases(
            suite=suite,
            seed=seed,
            sample_count=self.args.sample_count,
            only=only,
            repeat_pool=self.args.repeat_pool,
            inject_fail=self.args.inject_fail_case,
            inject_skip=self.args.inject_skip_case,
        )

        self.meta = {
            "design": self.args.design,
            "repo": self.repo,
            "cpu": self.cpu,
            "board_slot": self.board_slot,
            "global_clocks": self.global_clocks,
            "host": socket.gethostname(),
            "run_id": self.run_id,
            "seed": seed,
            "bundle_id": self.args.bundle_id,
            "design_sha": "",
            "env_scripts_sha": "",
            "overall_status": "RUNNING",
            "post_board_state": "pending",
            "nfs_log_dir": str(self.nfs_log_dir) if self.nfs_log_dir else "",
        }
        if self.nfs_log_dir is not None:
            try:
                (self.nfs_log_dir / "logs").mkdir(parents=True, exist_ok=True)
                prune_old_run_dirs(self.nfs_log_dir.parent, self.args.keep_run_logs, self.run_id)
                print(f"INFO: persisting per-case logs to {self.nfs_log_dir}", flush=True)
            except OSError as exc:
                print(f"WARN: failed to init NFS log dir {self.nfs_log_dir}: {exc}", flush=True)
                self.nfs_log_dir = None
                self.meta["nfs_log_dir"] = ""
        # Immediately replace any prior workspace outputs before touching hardware.
        write_outputs(self.out_dir, self.meta, self.results, None, self.nfs_log_dir)

        if self.args.dry_run:
            for c in cases:
                if not c.enabled:
                    self.results.append(CaseResult(c.name, c.group, c.mode, "SKIPPED", note=c.skip_reason or "enabled=false"))
                elif self.args.inject_fail_case and c.name == "injected-fail":
                    self.results.append(CaseResult(c.name, c.group, c.mode, "FAIL", duration_sec=0.1, rc=1, note="dry-run injected fail"))
                else:
                    self.results.append(CaseResult(c.name, c.group, c.mode, "PASS", duration_sec=0.1, rc=0))
            fail_cnt = sum(1 for r in self.results if r.status == "FAIL")
            self.meta["overall_status"] = "FAIL" if fail_cnt else "PASS"
            self.meta["post_board_state"] = "dry-run"
            write_outputs(self.out_dir, self.meta, self.results, self.args.summary_file)
            return 1 if fail_cnt else 0

        bundle_id = ""
        exit_code = 0
        try:
            bundle_id, nfs_bundle, manifest = self.resolve_bundle()
            self.meta["bundle_id"] = bundle_id
            self.meta["design_sha"] = manifest.get("design_sha", "")
            self.meta["env_scripts_sha"] = manifest.get("env_scripts_sha", "")
            if not self.args.seed:
                self.meta["seed"] = f"{dt.datetime.now(dt.timezone.utc).strftime('%Y%m%d')}-{manifest.get('design_sha', 'latest')[:7]}"
                if not only:
                    cases = select_cases(
                        suite=suite,
                        seed=self.meta["seed"],
                        sample_count=self.args.sample_count,
                        only=only,
                        repeat_pool=self.args.repeat_pool,
                        inject_fail=self.args.inject_fail_case,
                        inject_skip=self.args.inject_skip_case,
                    )

            print(f"INFO: sync runtime scripts to {self.remote_host}:{self.remote_scripts_dir}", flush=True)
            self.sync_runtime_scripts()

            print(f"INFO: check board ownership for {self.board_slot} (repo={self.repo}, design={self.args.design})", flush=True)
            q_out = self.query_fpgas()
            slot_info = parse_fpga_status_line(q_out, self.board_slot)
            lock_data = self.read_lock()
            action, reason = can_reclaim_slot(
                slot_info, lock_data, self.board_slot, self.remote_root,
                current_repo=self.repo, current_design=self.args.design,
            )
            print(f"INFO: board check -> {action}: {reason}", flush=True)
            if action == "blocked":
                self.meta["overall_status"] = "BLOCKED"
                self.meta["blocked_reason"] = reason
                self.meta["post_board_state"] = "untouched (blocked)"
                write_outputs(self.out_dir, self.meta, self.results, self.args.summary_file)
                return 3
            if action == "reclaim":
                old_rw = lock_data["runtime_work"]
                print(f"INFO: reclaiming CI-owned session {old_rw}", flush=True)
                self.stop_runtime_work(old_rw, timeout=90)
                q_after = parse_fpga_status_line(self.query_fpgas(), self.board_slot)
                if not q_after or not q_after["free"]:
                    msg = f"failed to return {self.board_slot} to link down false after reclaiming CI lock"
                    self.meta["overall_status"] = "BLOCKED"
                    self.meta["blocked_reason"] = msg
                    write_outputs(self.out_dir, self.meta, self.results, self.args.summary_file)
                    return 3

            self.write_lock(bundle_id)
            print(f"INFO: programming {bundle_id} onto {self.board_slot}", flush=True)
            self.remote_make("uvhs_write_bitstream", bundle_id, timeout=300)
            self.runtime_started = True
            self.stage_and_flash_bootrom(bundle_id)
            self.remote_make("uvhs_runtime_status", bundle_id, timeout=60)

            listen_ip = self.args.relay_listen or detect_local_ip(self.remote_host)
            print(f"INFO: running {len(cases)} case(s) via relay listen={listen_ip}", flush=True)

            need_reset = False
            for idx, spec in enumerate(cases):
                if self.preempted_sig:
                    for rem in cases[idx:]:
                        self.results.append(CaseResult(rem.name, rem.group, rem.mode, "PREEMPTED", note=f"preempted by {self.preempted_sig}"))
                    break
                if need_reset and self.reset_between_cases and spec.enabled:
                    print(f"INFO: resetting CPU (SW5) before {spec.name}", flush=True)
                    self.remote_make("uvhs_reset_cpu", bundle_id, timeout=60)
                print(f"=== [{idx + 1}/{len(cases)}] {spec.name} (mode={spec.mode}, enabled={spec.enabled}) ===", flush=True)
                res = self.run_case(spec, nfs_bundle, listen_ip)
                self.persist_case_logs(res)
                self.results.append(res)
                print(f"--- {spec.name}: {res.status} ({res.duration_sec:.1f}s) {res.note}", flush=True)
                if res.status == "FAIL":
                    log_ref = res.nfs_log_file or res.log_file
                    print(f"::group::FAIL tail: {spec.name} ({log_ref})", flush=True)
                    tail_text = extract_failure_tail(res.log_file, max_lines=60)
                    if tail_text:
                        print(tail_text, flush=True)
                    print("::endgroup::", flush=True)
                # Flush partial results after each case so even a SIGKILL leaves state!
                self.meta["overall_status"] = "RUNNING"
                write_outputs(self.out_dir, self.meta, self.results, None, self.nfs_log_dir)

                if res.status == "PREEMPTED":
                    for rem in cases[idx + 1:]:
                        self.results.append(CaseResult(rem.name, rem.group, rem.mode, "PREEMPTED", note=f"preempted by {self.preempted_sig}"))
                    break
                if res.status == "FAIL" and idx + 1 < len(cases):
                    has_more_runnable = any(c.enabled for c in cases[idx + 1:])
                    if has_more_runnable:
                        hard = self.hard_recover_on_fail or (
                            "TIMEOUT" in res.note
                            or "STUCK" in res.note
                            or "Relay/GBus" in res.note
                            or "RefFork" in res.note
                        )
                        try:
                            self.recover_after_fail(bundle_id, hard_recover=hard)
                            need_reset = False
                        except PreemptSignal as exc:
                            self.preempted_sig = exc.sig_name
                            for rem in cases[idx + 1:]:
                                self.results.append(CaseResult(rem.name, rem.group, rem.mode, "PREEMPTED", note=f"preempted by {exc.sig_name}"))
                            break
                        except Exception as rec_err:
                            print(f"WARN: recovery failed ({rec_err}), attempting hard recovery", flush=True)
                            self.recover_after_fail(bundle_id, hard_recover=True)
                            need_reset = False
                elif spec.enabled and res.status == "PASS":
                    need_reset = True

        except PreemptSignal as exc:
            self.preempted_sig = exc.sig_name
            seen = {r.name for r in self.results}
            for rem in cases:
                if rem.name not in seen:
                    self.results.append(CaseResult(rem.name, rem.group, rem.mode, "PREEMPTED", note=f"preempted by {exc.sig_name}"))
            self.meta["overall_status"] = "PREEMPTED"
            self.meta["post_board_state"] = "releasing (preempted)"
            write_outputs(self.out_dir, self.meta, self.results, None, self.nfs_log_dir)
        except Exception as exc:
            self.meta["overall_status"] = "ERROR"
            self.meta["blocked_reason"] = str(exc)
            raise
        finally:
            # Disable preemption handler during cleanup so teardown finishes cleanly.
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            if self.preempted_sig:
                seen = {r.name for r in self.results}
                for rem in cases:
                    if rem.name not in seen:
                        self.results.append(CaseResult(rem.name, rem.group, rem.mode, "PREEMPTED", note=f"preempted by {self.preempted_sig}"))
                self.meta["overall_status"] = "PREEMPTED"
                self.meta["post_board_state"] = "releasing (preempted)"
                write_outputs(self.out_dir, self.meta, self.results, None, self.nfs_log_dir)
            if self.active_proc is not None:
                try:
                    os.killpg(self.active_proc.pid, signal.SIGINT)
                    self.active_proc.wait(timeout=1.5)
                except Exception:
                    try:
                        os.killpg(self.active_proc.pid, signal.SIGKILL)
                    except Exception:
                        pass
            if self.lock_acquired:
                try:
                    print("INFO: stopping UVHS runtime session and releasing board...", flush=True)
                    self.stop_runtime_work(self.runtime_work, timeout=90)
                except Exception as exc:
                    print(f"WARN: stop_runtime_work failed: {exc}", flush=True)
                try:
                    q_post = parse_fpga_status_line(self.query_fpgas(), self.board_slot)
                    if q_post and q_post["free"]:
                        self.meta["post_board_state"] = f"{self.board_slot.upper()} link down false"
                    else:
                        self.meta["post_board_state"] = f"NOT FREE: {q_post['raw'] if q_post else 'missing'}"
                except Exception as exc:
                    self.meta["post_board_state"] = f"query error: {exc}"
                self.release_lock()
                # Preserve runtime logs then remove scratch runtime directory.
                try:
                    save_cmd = (
                        f"if [[ -d {shlex.quote(self.runtime_work)} ]]; then "
                        f"mkdir -p {shlex.quote(self.remote_root + '/logs/' + self.run_id)}; "
                        f"cp -f {shlex.quote(self.runtime_work + '/uv_shell.log')} {shlex.quote(self.remote_root + '/logs/' + self.run_id + '/uv_shell.log')} 2>/dev/null || true; "
                        f"fi; rm -rf {shlex.quote(self.env_scripts_home)}"
                    )
                    self.ssh(save_cmd, timeout=60, check=False)
                except Exception:
                    pass
            if self.meta.get("overall_status") == "ERROR":
                write_outputs(self.out_dir, self.meta, self.results, self.args.summary_file, self.nfs_log_dir)

        fail_cnt = sum(1 for r in self.results if r.status == "FAIL")
        preempt_cnt = sum(1 for r in self.results if r.status == "PREEMPTED")
        if self.preempted_sig or (preempt_cnt > 0 and fail_cnt == 0):
            self.meta["overall_status"] = "PREEMPTED"
            exit_code = 0
        elif fail_cnt > 0:
            self.meta["overall_status"] = "FAIL"
            exit_code = 1
        elif self.meta.get("overall_status") == "BLOCKED":
            exit_code = 3
        else:
            self.meta["overall_status"] = "PASS"
            exit_code = 0

        write_outputs(self.out_dir, self.meta, self.results, self.args.summary_file, self.nfs_log_dir)
        print(
            f"UVHS_CI_RUN_DONE status={self.meta['overall_status']} fail={fail_cnt} "
            f"preempted={preempt_cnt} post={self.meta['post_board_state']}",
            flush=True,
        )
        return exit_code


def parse_args(argv: Optional[List[str]] = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="UVHS VP1902 single-job board regression runner")
    default_env = str(Path(__file__).resolve().parents[2])
    p.add_argument("--suite", default=str(Path(__file__).resolve().parent / "workloads-nutshell.json"))
    p.add_argument("--design", default="nutshell")
    p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""))
    p.add_argument("--bundle-id", default="latest")
    p.add_argument("--board-slot", default="b0.f3")
    p.add_argument("--allow-other-slot", action="store_true")
    p.add_argument("--global-clocks", default="")
    p.add_argument("--remote-host", default="hejian-1902")
    p.add_argument("--remote-root", default="/rd_scratch/uvhs-ci")
    p.add_argument("--nfs-bundle-root", default="/nfs/home/youkunlin/uvhs-ci/bundles")
    p.add_argument("--nfs-log-root", default="/nfs/home/youkunlin/uvhs-ci/run-logs",
                   help="Persistent NFS dir for per-case logs and rolling results (empty disables)")
    p.add_argument("--keep-run-logs", type=int, default=20,
                   help="Number of recent run directories to retain per design under --nfs-log-root")
    p.add_argument("--env-scripts-dir", default=default_env)
    p.add_argument("--relay-bin", default="/regr_backup/xuyinan/bin/fpga-gbus-relay")
    p.add_argument("--relay-env-script", default="/regr_backup/xuyinan/env_uvhs2.sh")
    p.add_argument("--relay-listen", default="")
    p.add_argument("--relay-port", type=int, default=55273)
    p.add_argument("--ssh-control-path", default="/tmp/ssh-cm-%u-%r@%h:%p")
    p.add_argument("--run-id", default="")
    p.add_argument("--seed", default="")
    p.add_argument("--bootrom-bin", default="", help="Optional bootrom binary to flash via uvhs_write_flash and pass as -F")
    p.add_argument("--flash-instance", default="", help="Optional UVHS_FLASH_INSTANCE override (e.g. 1)")
    p.add_argument("--sample-count", type=parse_sample_count, default=None,
                   help="0 or 'all' runs all enabled pool/SPEC cases; >0 randomly samples N; 'none'/-1 runs smoke only")
    p.add_argument("--only", default="")
    p.add_argument("--repeat-pool", type=int, default=1)
    p.add_argument("--inject-fail-case", action="store_true")
    p.add_argument("--inject-skip-case", action="store_true")
    p.add_argument("--out-dir", default="./ci-results")
    p.add_argument("--summary-file", default=os.environ.get("GITHUB_STEP_SUMMARY", ""))
    p.add_argument("--dry-run", action="store_true")
    return p.parse_args(argv)


def main() -> int:
    args = parse_args()
    runner = BoardRunner(args)
    return runner.run()


if __name__ == "__main__":
    sys.exit(main())
