import json
import runpy
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/analysis/gc-measure-report.py"
report = runpy.run_path(str(SCRIPT))


class PageUtilizationTest(unittest.TestCase):
    def test_weight_by_bytes_and_exclude_empty_pages(self):
        rows = [
            dict(page_bytes=600, live_bytes=110, hist_bytes=[300, 100, 0, 0, 0, 200, 0, 0, 0, 0, 0]),
            dict(page_bytes=100, live_bytes=20, hist_bytes=[0, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0]),
        ]
        self.assertEqual(report["page_utilization"](rows), {
            "empty_page_share": 300 / 700,
            "live_share_of_nonempty": 130 / 400,
            "sparse_share_of_nonempty": 200 / 400,
            "nonempty_slack_bytes_mean": 135,
        })

    def test_all_empty(self):
        rows = [dict(page_bytes=100, live_bytes=0, hist_bytes=[100] + [0] * 10)]
        result = report["page_utilization"](rows)
        self.assertEqual(result["empty_page_share"], 1)
        self.assertEqual(result["nonempty_slack_bytes_mean"], 0)
        self.assertEqual(result["live_share_of_nonempty"], 0)
        self.assertEqual(result["sparse_share_of_nonempty"], 0)

    def test_only_shutdown_collection(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "shutdown.log"
            path.write_text("diagnostic\nGC-MEASURE,n=1\n")
            output = subprocess.check_output([sys.executable, SCRIPT, "--json", "--drop-last", path])
            self.assertEqual(json.loads(output), {str(path): {"collections": 0}})
