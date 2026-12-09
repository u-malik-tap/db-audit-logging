import os
import sys
import unittest
from datetime import datetime, timezone

os.environ.setdefault("AWS_DEFAULT_REGION", "eu-west-1")
sys.path.insert(0, os.path.dirname(__file__))
import heartbeat_check as hc  # noqa: E402

NOW = 1_800_000_000.0


def obj(age_s):
    return {"LastModified": datetime.fromtimestamp(NOW - age_s, tz=timezone.utc)}


class EvaluateTests(unittest.TestCase):
    def ev(self, o, body):
        return hc.evaluate("h1", o, body, NOW, 15 * 60, 15 * 60, 1000)

    def test_healthy(self):
        self.assertEqual(self.ev(obj(60), {"failed": False, "last_success": NOW - 60, "gap": False}), [])

    def test_missing_object_is_silent(self):
        self.assertTrue(self.ev(None, None)[0].startswith("SILENT"))

    def test_old_heartbeat_is_silent(self):
        self.assertTrue(any(p.startswith("SILENT") for p in self.ev(obj(20 * 60), {})))

    def test_failing_for_long_enough(self):
        p = self.ev(obj(60), {"failed": True, "last_success": NOW - 30 * 60})
        self.assertTrue(any(x.startswith("FAILING") for x in p))

    def test_short_failure_is_tolerated(self):
        self.assertEqual(self.ev(obj(60), {"failed": True, "last_success": NOW - 120}), [])

    def test_never_succeeded(self):
        self.assertTrue(any("never succeeded" in x for x in self.ev(obj(60), {"failed": True, "last_success": 0})))

    def test_gap_is_reported(self):
        self.assertTrue(any(x.startswith("GAP") for x in self.ev(obj(60), {"gap": True, "last_success": NOW})))

    def test_backlog(self):
        self.assertTrue(any(x.startswith("STALE_BACKLOG") for x in self.ev(obj(60), {"pending_bytes": 5000, "last_success": NOW})))


if __name__ == "__main__":
    unittest.main()
