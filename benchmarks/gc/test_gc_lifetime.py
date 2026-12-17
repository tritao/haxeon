import io
import os
from pathlib import Path
import runpy
import subprocess
import tempfile
import unittest

report = runpy.run_path(str(Path(__file__).resolve().parents[2] / "scripts/analysis/gc-lifetime-report.py"))
HEADER = 'HL-LIFETIME\t1\nS\t1\t0\t24\t"make"\t"run"\n'


class LifetimeTest(unittest.TestCase):
    def test_merge_and_censor_final_cohort(self):
        data = (HEADER + 'S\t2\t0\t24\t"make"\t"run"\n'
                'D\t1\t5\t2\t0\t2\t3\t2\t0\t100\n'
                'D\t2\t1\t1\t0\t1\t0\t1\t0\t50\nC\t1\n'
                'D\t1\t3\t1\t2\t3\t2\t3\t2\t10\nC\t2\nC\t3\n')
        summary = report["summarize"](io.StringIO(data), drop_last=True)
        self.assertEqual(summary["collections"], 2)
        site, = summary["sites"]
        self.assertEqual((site["allocated_bytes"], site["first"], site["eligible"], site["second"]),
                         (216, 4, 3, 2))
        self.assertEqual((site["slack_bytes_mean"], site["mixed_old"]), (80, 2))
        self.assertEqual(report["summarize"](io.StringIO(data))["sites"][0]["eligible"], 4)

    def test_frame_totals_weight_each_size_and_keep_final_cohort_separate(self):
        data = (HEADER + 'S\t2\t1\t64\t"make"\t"other"\n'
                'D\t1\t5\t2\t0\t2\t0\t0\t0\t100\n'
                'D\t2\t3\t1\t0\t1\t0\t0\t0\t50\nC\t1\n'
                'D\t2\t1\t1\t1\t2\t0\t0\t0\t10\nC\t2\n')
        sites = report["summarize"](io.StringIO(data))["sites"]
        self.assertEqual(sorted(s["unmarked_bytes"] for s in sites), [72, 128])
        frame, = report["summarize"](io.StringIO(data), by_frame=True)["sites"]
        self.assertEqual((frame["frame"], frame["size"], frame["caller"]), ("make", None, None))
        self.assertEqual((frame["allocated_bytes"], frame["unmarked_bytes"]), (376, 200))
        self.assertEqual((frame["first"], frame["eligible"], frame["slack_bytes_mean"]), (4, 3, 80))

    def test_reject_incomplete_or_out_of_order(self):
        for data in ("", HEADER + "C\t2\n", HEADER + "D\t1\t1\t0\t0\t0\t0\t0\t0\t0\n"):
            with self.assertRaises(ValueError):
                report["summarize"](io.StringIO(data))

    @unittest.skipUnless(os.getenv("LIFETIME_VM") and os.getenv("LIFETIME_WORK"),
                         "set LIFETIME_VM and LIFETIME_WORK for the diagnostic VM test")
    def test_frame_cohorts(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = Path(tmp) / "frames.tsv"
            result = subprocess.check_output([os.environ["LIFETIME_VM"], os.environ["LIFETIME_WORK"], "frames"],
                                             env=dict(os.environ, HL_GC_LIFETIME_FILE=str(profile)), text=True)
            self.assertEqual(result.strip(), "147450866")
            with profile.open() as handle:
                summary = report["summarize"](handle, drop_last=True)
        self.assertEqual(summary["collections"], 64)
        cells = [r for r in summary["sites"] if "Workloads.chain(" in r["frame"]]
        retained, transient = sorted(cells, key=lambda r: r["allocated"])
        self.assertEqual(retained["allocated"], 4096 * 256)
        self.assertEqual(retained["second"], (4096 - 64) * 256)
        self.assertGreater(retained["mixed_old"], 0)
        self.assertEqual(transient["allocated"], 4096 * 4096)
        self.assertGreater(transient["mixed_dead"], 0)
        self.assertEqual(transient["second"], 0)
