import json
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "backend"))
from workbuddy_points import WorkBuddyPoints


def pulse(at, used):
    return {"accounts": [{"provider": "workbuddy", "observedAt": at,
                          "balance": {"denominator": 100, "remaining": 100 - used}}]}


def record(at, model, tokens, ident):
    stamp = datetime.fromisoformat(at.replace("Z", "+00:00")).timestamp()
    return {"at": stamp, "model": "WorkBuddy/" + model, "total": tokens,
            "session": "test-session", "record_id": ident}


class WorkBuddyPointsChecks(unittest.TestCase):
    def test_calibration_and_dedup_are_codex_only(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            status = root / "status.json"
            status.write_text(json.dumps({"modelCatalog": [{"id": "a", "cnMultiplier": "2x"},
                                                          {"id": "b", "cnMultiplier": "1x"}]}))
            legacy = root / "legacy.json"
            baseline = datetime(2026, 10, 27, 1, tzinfo=timezone.utc)
            legacy.write_text(json.dumps({"lastRate": 0.01, "denominator": 100,
                                         "lastObservedAt": baseline.timestamp(),
                                         "daily": {"2026-10-27": {"a": 999999}}}))
            tracker = WorkBuddyPoints(root / "points.sqlite3", status, legacy)
            rows = [record("2026-10-27T00:30:00Z", "a", 10, "1")]
            first = tracker.calculate(rows, pulse("2026-10-27T01:00:00Z", 20), baseline)
            self.assertAlmostEqual(first["today"]["a"], 0.2)
            rows += [record("2026-10-27T01:30:00Z", "a", 10, "2"),
                     record("2026-10-27T01:40:00Z", "b", 10, "3")]
            now = datetime(2026, 10, 27, 2, tzinfo=timezone.utc)
            updated = tracker.calculate(rows, pulse("2026-10-27T02:00:00Z", 30), now)
            self.assertAlmostEqual(updated["today"]["a"], 0.2 + 20 / 3)
            self.assertAlmostEqual(updated["today"]["b"], 10 / 3)
            again = tracker.calculate(rows, pulse("2026-10-27T02:00:00Z", 30), now)
            self.assertEqual(again, updated)
            self.assertEqual((root / "points.sqlite3").stat().st_mode & 0o777, 0o600)

    def test_ledger_rows_share_new_deltas_and_zero_settled_history(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            status = root / "status.json"
            status.write_text(json.dumps({"modelCatalog": [{"id": "a", "cnMultiplier": "1x"}]}))
            start = datetime(2026, 10, 27, 1, tzinfo=timezone.utc)
            legacy = root / "legacy.json"
            legacy.write_text(json.dumps({"lastRate": 2, "denominator": 100, "lastObservedAt": start.timestamp()}))
            tracker = WorkBuddyPoints(root / "points.sqlite3", status, legacy)
            codex_old = record("2026-10-27T00:30:00Z", "a", 10, "1")
            tracker.calculate([codex_old], pulse("2026-10-27T01:00:00Z", 20), start)
            # Simulate a database written before ledger rows were tracked.
            import sqlite3
            from contextlib import closing
            with closing(sqlite3.connect(root / "points.sqlite3")) as db, db:
                db.execute("DELETE FROM meta WHERE key='ledgerTracked'")
            ledger_old = {**record("2026-10-27T00:40:00Z", "a", 10, "x"), "session": "opencodex"}
            ledger_new = {**record("2026-10-27T01:30:00Z", "a", 30, "y"), "session": "opencodex"}
            codex_new = record("2026-10-27T01:40:00Z", "a", 10, "2")
            now = datetime(2026, 10, 27, 2, tzinfo=timezone.utc)
            result = tracker.calculate([codex_old, ledger_old, ledger_new, codex_new],
                                       pulse("2026-10-27T02:00:00Z", 40), now)
            # 20 new points split 30:10 between ledger and Codex; history unchanged.
            self.assertAlmostEqual(result["today"]["a"], 20 + 20)

    def test_missing_calibration_is_not_fabricated(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "status.json").write_text(json.dumps({"modelCatalog": [{"id": "a", "cnMultiplier": "1x"}]}))
            (root / "legacy.json").write_text(json.dumps({"daily": {"2026-10-27": {"a": 5000}}}))
            tracker = WorkBuddyPoints(root / "points.sqlite3", root / "status.json", root / "legacy.json")
            now = datetime(2026, 10, 27, 2, tzinfo=timezone.utc)
            result = tracker.calculate([record("2026-10-27T01:00:00Z", "a", 100, "1")],
                                       pulse("2026-10-27T02:00:00Z", 10), now)
            self.assertIsNone(result["today"]["a"])


if __name__ == "__main__":
    unittest.main()
