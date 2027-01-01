#!/usr/bin/env python3
"""Unit tests for fpga_diff/ci/run_suite.py (no hardware required)."""

import json
import os
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_suite  # noqa: E402


class TestRunSuite(unittest.TestCase):
    def test_validate_board_slot_guards(self):
        self.assertEqual(run_suite.validate_board_slot("b0.f3"), ("b0.f3", 0, 3))
        self.assertEqual(run_suite.validate_board_slot("B0.F3"), ("b0.f3", 0, 3))
        self.assertEqual(run_suite.validate_board_slot("b0.f2"), ("b0.f2", 0, 2))
        self.assertEqual(run_suite.validate_board_slot("B0.F2"), ("b0.f2", 0, 2))
        for bad in ("b0.f0", "b0.f1", "b1.f0", "b1.f1"):
            with self.assertRaises(ValueError):
                run_suite.validate_board_slot(bad)
            with self.assertRaises(ValueError):
                run_suite.validate_board_slot(bad, allow_other=True)
        with self.assertRaises(ValueError):
            run_suite.validate_board_slot("b0.f4")
        self.assertEqual(run_suite.SLOT_DEFAULT_CLOCKS["b0.f3"], "14 15 16 17")
        self.assertEqual(run_suite.SLOT_DEFAULT_CLOCKS["b0.f2"], "18 19 20 21")

    def test_reclaim_protocol_cross_repo(self):
        q = """
uvhs-ethusb  B0.F1  B0.F1  on  link up   root  false  0000
uvhs-ethusb  B0.F3  B0.F3  on  link down       false  0000
uvhs-ethusb  B0.F2  B0.F2  on  link down       false  0000
"""
        info = run_suite.parse_fpga_status_line(q, "b0.f3")
        self.assertTrue(info["free"])
        self.assertEqual(
            run_suite.can_reclaim_slot(
                info, None, "b0.f3", "/rd_scratch/uvhs-ci",
                current_repo="klin02/XiangShan", current_design="xs-v2",
            )[0],
            "free",
        )

        q_busy = "uvhs-ethusb  B0.F3  B0.F3  on  link up  xuyinan  false  0000"
        busy_info = run_suite.parse_fpga_status_line(q_busy, "b0.f3")
        self.assertFalse(busy_info["free"])
        # No lock / non-CI owner -> BLOCKED
        self.assertEqual(
            run_suite.can_reclaim_slot(
                busy_info, None, "b0.f3", "/rd_scratch/uvhs-ci",
                current_repo="klin02/XiangShan", current_design="xs-v2",
            )[0],
            "blocked",
        )
        # NutShell lock on b0.f3 -> BLOCKED for XS V2
        self.assertEqual(
            run_suite.can_reclaim_slot(
                busy_info,
                {
                    "owner": "uvhs-ci", "repo": "klin02/NutShell", "design": "nutshell",
                    "board_slot": "b0.f3", "run_id": "r0",
                    "runtime_work": "/rd_scratch/uvhs-ci/runtime/r0",
                },
                "b0.f3", "/rd_scratch/uvhs-ci",
                current_repo="klin02/XiangShan", current_design="xs-v2",
            )[0],
            "blocked",
        )
        # Legacy lock without repo -> BLOCKED
        self.assertEqual(
            run_suite.can_reclaim_slot(
                busy_info,
                {
                    "owner": "uvhs-ci", "design": "xs-v2",
                    "board_slot": "b0.f3", "run_id": "r0",
                    "runtime_work": "/rd_scratch/uvhs-ci/runtime/r0",
                },
                "b0.f3", "/rd_scratch/uvhs-ci",
                current_repo="klin02/XiangShan", current_design="xs-v2",
            )[0],
            "blocked",
        )
        # Different design in same repo -> BLOCKED
        self.assertEqual(
            run_suite.can_reclaim_slot(
                busy_info,
                {
                    "owner": "uvhs-ci", "repo": "klin02/XiangShan", "design": "xs-v3",
                    "board_slot": "b0.f3", "run_id": "r1",
                    "runtime_work": "/rd_scratch/uvhs-ci/runtime/r1",
                },
                "b0.f3", "/rd_scratch/uvhs-ci",
                current_repo="klin02/XiangShan", current_design="xs-v2",
            )[0],
            "blocked",
        )
        # Exact matching repo + design + owner -> reclaim
        self.assertEqual(
            run_suite.can_reclaim_slot(
                busy_info,
                {
                    "owner": "uvhs-ci", "repo": "klin02/XiangShan", "design": "xs-v2",
                    "board_slot": "b0.f3", "run_id": "r1",
                    "runtime_work": "/rd_scratch/uvhs-ci/runtime/r1",
                },
                "b0.f3", "/rd_scratch/uvhs-ci",
                current_repo="klin02/XiangShan", current_design="xs-v2",
            )[0],
            "reclaim",
        )

    def test_sampling_reproducible_and_all(self):
        suite = {
            "smoke": [{"name": "s1", "image": "a"}],
            "pool": [
                {"name": f"p{i}", "image": "b", "enabled": True} for i in range(5)
            ] + [{"name": "p_off", "image": "c", "enabled": False, "skip_reason": "disabled"}],
            "sample_count": 0,
        }
        # sample_count=0 or 'all' runs ALL enabled pool cases + disabled cases
        all_0 = [c.name for c in run_suite.select_cases(suite, "20261231-abc", 0, None, 1, False, False)]
        self.assertEqual(all_0, ["s1", "p0", "p1", "p2", "p3", "p4", "p_off"])
        self.assertEqual(run_suite.parse_sample_count("all"), 0)
        self.assertEqual(run_suite.parse_sample_count("0"), 0)
        self.assertEqual(run_suite.parse_sample_count("none"), -1)

        # Positive sample_count is reproducible
        a = [c.name for c in run_suite.select_cases(suite, "20261231-abc", 2, None, 1, False, False)]
        b = [c.name for c in run_suite.select_cases(suite, "20261231-abc", 2, None, 1, False, False)]
        self.assertEqual(a, b)
        self.assertEqual(a[0], "s1")
        self.assertIn("p_off", a)
        self.assertEqual(len(a), 4)

    def test_case_insensitive_good_trap(self):
        spec = run_suite.CaseSpec(name="perlbench", image="x", pass_regex=r"HIT GOOD TRAP")
        st, note = run_suite.classify_case_output(spec, 0, "Hit GOOD TRAP\n", False)
        self.assertEqual(st, "PASS")
        self.assertEqual(note, "")
        self.assertEqual(
            run_suite.classify_case_output(spec, 0, "HIT CRITICAL ERROR\nHIT GOOD TRAP\n", False),
            ("FAIL", "HIT CRITICAL ERROR (double trap)"),
        )
        self.assertEqual(
            run_suite.classify_case_output(spec, 134, "relay control lock: Input/output error\n", False),
            ("FAIL", "Relay/GBus transport error"),
        )
        self.assertEqual(
            run_suite.classify_case_output(spec, 1, "RefForkLocalFailure Generation=0\n", False),
            ("FAIL", "RefFork failure"),
        )
        exceed_spec = run_suite.CaseSpec(
            name="spec06-400_perlbench",
            image="x",
            ref_mode="fork",
            pass_regex=r"HIT GOOD TRAP|EXCEEDING INSTR LIMIT",
            accept_exceed=True,
        )
        self.assertEqual(
            run_suite.classify_case_output(
                exceed_spec, 1, "Core 0: EXCEEDING INSTR LIMIT at pc = 0x0\nRefForkSummary MATCH Segments=1\n", False
            ),
            ("PASS", "EXCEEDING INSTR LIMIT (accepted)"),
        )
        self.assertEqual(
            run_suite.classify_case_output(
                exceed_spec, 1, "Core 0: EXCEEDING INSTR LIMIT at pc = 0x0\n", False
            ),
            ("FAIL", "EXCEEDING INSTR LIMIT without RefForkSummary MATCH"),
        )

    def test_four_state_outputs_and_skip_not_error(self):
        with tempfile.TemporaryDirectory() as td:
            out = Path(td)
            summary = out / "gh_summary.md"
            results = [
                run_suite.CaseResult("smoke1", "smoke", "diff", "PASS", 1.2, 0, "100", "80", "0.80"),
                run_suite.CaseResult("skip1", "drill", "diff", "SKIPPED", 0.0, None, note="disabled"),
                run_suite.CaseResult("pre1", "pool", "diff", "PREEMPTED", 0.0, None, note="SIGTERM"),
                run_suite.CaseResult("fail1", "drill", "diff", "FAIL", 2.0, 1, note="MISMATCH", log_file="/tmp/fail1.log"),
            ]
            meta = {"design": "xs-v2", "board_slot": "b0.f3", "overall_status": "FAIL", "bundle_id": "b1", "design_sha": "1234567890", "env_scripts_sha": "abcdef1234"}
            run_suite.write_outputs(out, meta, results, str(summary))
            root = ET.parse(out / "junit.xml").getroot()
            self.assertEqual(root.attrib["tests"], "4")
            self.assertEqual(root.attrib["failures"], "1")
            self.assertEqual(root.attrib["skipped"], "2")
            data = json.loads((out / "results.json").read_text())
            self.assertEqual(data["counts"], {"PASS": 1, "FAIL": 1, "SKIPPED": 1, "PREEMPTED": 1})
            md = summary.read_text()
            self.assertIn("SKIPPED", md)
            self.assertIn("PREEMPTED", md)

    def test_nfs_log_persistence_and_failure_details(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            out = root / "out"
            nfs_dir = root / "nfs-logs" / "xs-v2" / "run-cur"
            (out / "logs").mkdir(parents=True)
            log_file = out / "logs" / "case1.log"
            log_file.write_text("\n".join(f"line-{i}" for i in range(80)) + "\n", encoding="utf-8")
            relay_file = out / "logs" / "case1.relay.log"
            relay_file.write_text("READY\n", encoding="utf-8")

            # Seed 3 old run dirs and verify pruning keeps latest keep=2 (1 old + current)
            for idx in range(3):
                d = nfs_dir.parent / f"old-{idx}"
                d.mkdir(parents=True)
                os.utime(d, (1000 + idx, 1000 + idx))
            run_suite.prune_old_run_dirs(nfs_dir.parent, keep=2, current_run_id="run-cur")
            remaining = sorted(p.name for p in nfs_dir.parent.iterdir() if p.is_dir())
            self.assertEqual(remaining, ["old-2"])

            args = run_suite.parse_args([
                "--design", "xs-v2", "--run-id", "run-cur",
                "--nfs-log-root", str(root / "nfs-logs"),
                "--out-dir", str(out),
            ])
            runner = run_suite.BoardRunner(args)
            res = run_suite.CaseResult("case1", "pool", "diff", "FAIL", 3.0, 1, note="DiffTest MISMATCH", log_file=str(log_file))
            runner.persist_case_logs(res)
            self.assertTrue((nfs_dir / "logs" / "case1.log").is_file())
            self.assertTrue((nfs_dir / "logs" / "case1.relay.log").is_file())
            self.assertEqual(res.nfs_log_file, str(nfs_dir / "logs" / "case1.log"))
            tail_txt = run_suite.extract_failure_tail(str(log_file), max_lines=60)
            self.assertIn("line-79", tail_txt)
            self.assertNotIn("line-19\n", tail_txt)

            meta = {"design": "xs-v2", "board_slot": "b0.f3", "overall_status": "FAIL", "nfs_log_dir": str(nfs_dir)}
            summary = out / "gh_summary.md"
            run_suite.write_outputs(out, meta, [res], str(summary), nfs_dir)
            self.assertTrue((nfs_dir / "results.json").is_file())
            self.assertTrue((nfs_dir / "summary.md").is_file())
            md = summary.read_text()
            self.assertIn(str(nfs_dir / "logs" / "case1.log"), md)
            self.assertIn("### Failure Details", md)
            self.assertIn("line-79", md)

    def test_dry_run_skip_only_passes(self):
        with tempfile.TemporaryDirectory() as td:
            out = Path(td)
            args = run_suite.parse_args([
                "--dry-run", "--design", "xs-v3", "--board-slot", "b0.f2",
                "--repo", "klin02/XiangShan",
                "--inject-skip-case", "--out-dir", str(out), "--summary-file", str(out / "s.md"),
            ])
            runner = run_suite.BoardRunner(args)
            self.assertEqual(runner.global_clocks, "18 19 20 21")
            self.assertEqual(runner.gbus_fpga, 2)
            rc = runner.run()
            self.assertEqual(rc, 0)
            data = json.loads((out / "results.json").read_text())
            self.assertGreaterEqual(data["counts"]["SKIPPED"], 1)
            self.assertEqual(data["counts"]["FAIL"], 0)

    def test_dry_run_fail_continues(self):
        with tempfile.TemporaryDirectory() as td:
            out = Path(td)
            args = run_suite.parse_args([
                "--dry-run", "--design", "xs-v2", "--board-slot", "b0.f3",
                "--repo", "klin02/XiangShan", "--sample-count", "all",
                "--inject-fail-case", "--inject-skip-case",
                "--out-dir", str(out), "--summary-file", str(out / "s.md"),
            ])
            rc = run_suite.BoardRunner(args).run()
            self.assertEqual(rc, 1)
            data = json.loads((out / "results.json").read_text())
            self.assertEqual(data["counts"]["FAIL"], 1)
            self.assertGreaterEqual(data["counts"]["PASS"], 2)
            self.assertGreaterEqual(data["counts"]["SKIPPED"], 1)


if __name__ == "__main__":
    unittest.main()
