#!/usr/bin/env python3
"""Unit tests for fpga_diff/ci/run_suite.py (no hardware required)."""

import json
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
        for bad in ("b0.f0", "b0.f1", "b1.f0", "b1.f1", "b1.f2"):
            with self.assertRaises(ValueError):
                run_suite.validate_board_slot(bad)
        for forbidden in ("b0.f0", "b0.f1", "b1.f0", "b1.f1"):
            with self.assertRaises(ValueError):
                run_suite.validate_board_slot(forbidden, allow_other=True)

    def test_reclaim_protocol(self):
        q = """
uvhs-ethusb  B0.F1  B0.F1  on  link up   root  false  0000
uvhs-ethusb  B0.F3  B0.F3  on  link down       false  0000
"""
        info = run_suite.parse_fpga_status_line(q, "b0.f3")
        self.assertTrue(info["free"])
        self.assertEqual(run_suite.can_reclaim_slot(info, None, "b0.f3", "/rd_scratch/uvhs-ci")[0], "free")

        q_busy = "uvhs-ethusb  B0.F3  B0.F3  on  link up  xuyinan  false  0000"
        busy_info = run_suite.parse_fpga_status_line(q_busy, "b0.f3")
        self.assertFalse(busy_info["free"])
        # Non-CI user -> BLOCKED
        self.assertEqual(run_suite.can_reclaim_slot(busy_info, None, "b0.f3", "/rd_scratch/uvhs-ci")[0], "blocked")
        self.assertEqual(
            run_suite.can_reclaim_slot(
                busy_info, {"owner": "someone", "board_slot": "b0.f3", "runtime_work": "/rd_scratch/uvhs-ci/runtime/r1"},
                "b0.f3", "/rd_scratch/uvhs-ci",
            )[0],
            "blocked",
        )
        # Matching CI lock (same owner/design/repo) -> reclaim
        self.assertEqual(
            run_suite.can_reclaim_slot(
                busy_info,
                {
                    "owner": "uvhs-ci",
                    "repo": "klin02/riscv-boom",
                    "design": "boom",
                    "board_slot": "b0.f3",
                    "run_id": "r1",
                    "runtime_work": "/rd_scratch/uvhs-ci/runtime/r1",
                },
                "b0.f3",
                "/rd_scratch/uvhs-ci",
                design="boom",
                repo="klin02/riscv-boom",
            )[0],
            "reclaim",
        )
        # Cross-design or cross-repo CI lock -> BLOCKED (never steal another design/repo!)
        for bad_lock in (
            {
                "owner": "uvhs-ci",
                "repo": "klin02/NutShell",
                "design": "nutshell",
                "board_slot": "b0.f3",
                "run_id": "r1",
                "runtime_work": "/rd_scratch/uvhs-ci/runtime/r1",
            },
            {
                "owner": "uvhs-ci",
                "repo": "klin02/NutShell",
                "design": "boom",
                "board_slot": "b0.f3",
                "run_id": "r1",
                "runtime_work": "/rd_scratch/uvhs-ci/runtime/r1",
            },
        ):
            self.assertEqual(
                run_suite.can_reclaim_slot(
                    busy_info, bad_lock, "b0.f3", "/rd_scratch/uvhs-ci",
                    design="boom", repo="klin02/riscv-boom",
                )[0],
                "blocked",
            )

    def test_sampling_reproducible(self):
        suite = {
            "smoke": [{"name": "s1", "image": "a"}],
            "pool": [
                {"name": f"p{i}", "image": "b", "enabled": True} for i in range(5)
            ] + [{"name": "p_off", "image": "c", "enabled": False, "skip_reason": "disabled"}],
            "sample_count": 2,
        }
        a = [c.name for c in run_suite.select_cases(suite, "20261231-abc", 2, None, 1, False, False)]
        b = [c.name for c in run_suite.select_cases(suite, "20261231-abc", 2, None, 1, False, False)]
        self.assertEqual(a, b)
        self.assertEqual(a[0], "s1")
        self.assertIn("p_off", a)
        self.assertEqual(len(a), 4)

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
            meta = {"design": "nutshell", "board_slot": "b0.f3", "overall_status": "FAIL", "bundle_id": "b1", "design_sha": "1234567890", "env_scripts_sha": "abcdef1234"}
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

    def test_dry_run_skip_only_passes(self):
        with tempfile.TemporaryDirectory() as td:
            out = Path(td)
            args = run_suite.parse_args([
                "--dry-run", "--inject-skip-case", "--out-dir", str(out), "--summary-file", str(out / "s.md"),
            ])
            rc = run_suite.BoardRunner(args).run()
            self.assertEqual(rc, 0)
            data = json.loads((out / "results.json").read_text())
            self.assertGreaterEqual(data["counts"]["SKIPPED"], 1)
            self.assertEqual(data["counts"]["FAIL"], 0)

    def test_dry_run_fail_continues(self):
        with tempfile.TemporaryDirectory() as td:
            out = Path(td)
            args = run_suite.parse_args([
                "--dry-run", "--inject-fail-case", "--inject-skip-case",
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
