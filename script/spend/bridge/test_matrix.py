"""A filtered Forge run must not replace the full capability table."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class MatrixTest(unittest.TestCase):
    def test_rejects_filtered_runs(self):
        for option, pattern, missing in [
            ("FOUNDRY_MATCH_TEST", "^test_refund_full", "scenarios"),
            ("FOUNDRY_MATCH_CONTRACT", "^Bridge_EA_Stablecoin$", "setups"),
        ]:
            with self.subTest(option=option), tempfile.TemporaryDirectory() as tmp:
                out = Path(tmp) / "matrix.md"
                out.write_text("previous report")
                run = subprocess.run(
                    [sys.executable, Path(__file__).with_name("matrix.py"), "--out", out],
                    env={**os.environ, option: pattern},
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(run.returncode, 0)
                self.assertIn(f"missing {missing}", run.stderr)
                self.assertEqual(out.read_text(), "previous report")


if __name__ == "__main__":
    unittest.main()
