"""Check the units and recorded samples without booting another VM."""
from pathlib import Path
import json
import unittest

from report import resource_usage


class ResourceTest(unittest.TestCase):
    def test_cpu_uses_elapsed_time_and_memory_uses_median(self):
        # 6 CPU seconds in a minute is 100 mCPU. The final RAM spike is atypical.
        samples = [
            {"time": 30 + 5 * i, "busy_ticks": 750 + 50 * i, "used_kib": 2048}
            for i in range(13)
        ]
        samples[-1]["used_kib"] = 8192
        window = {"samples": samples, "ticks_per_second": 100}
        self.assertEqual(resource_usage(window), (100, 2))

        samples.pop()
        with self.assertRaises(ValueError):
            resource_usage(window)

    def test_paired_runs(self):
        root = Path(__file__).parent / "results/resources"
        for pair in ("first", "second"):
            for stack in ("ir", "cilium"):
                with self.subTest(pair=pair, stack=stack):
                    record = json.loads((root / f"{pair}-{stack}.json").read_text())
                    self.assertEqual(record["stack"], stack)
                    idle, loaded = record["resources"]
                    self.assertEqual([idle["rps"], loaded["rps"]], [0, 100])
                    self.assertEqual(loaded["batch"]["n"], 6000)
                    self.assertEqual(loaded["batch"]["timeouts"], 0)
                    self.assertAlmostEqual(loaded["batch"]["seconds"], 60, delta=0.1)
                    for window in (idle, loaded):
                        cpu, memory = resource_usage(window)
                        self.assertTrue(0 <= cpu <= 2000)
                        self.assertTrue(0 < memory <= 4096)


if __name__ == "__main__":
    unittest.main()
