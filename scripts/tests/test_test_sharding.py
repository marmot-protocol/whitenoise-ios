"""Exercise shard partitioning and simulator selection in scripts/test-sharded.py."""
import importlib.util
import os
import pathlib
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/test-sharded.py"
SPEC = importlib.util.spec_from_file_location("test_sharded", SCRIPT)
SHARDED = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(SHARDED)


class TestShardingTests(unittest.TestCase):
    def test_format_swift_testing_func_id(self):
        self.assertEqual(SHARDED.format_swift_testing_func_id("foo", ""), "foo()")
        self.assertEqual(SHARDED.format_swift_testing_func_id("foo", "afterSending sends: Bool"), "foo(afterSending:)")
        self.assertEqual(SHARDED.format_swift_testing_func_id("foo", "_ value: Int, flag: Bool"), "foo(_:flag:)")
        self.assertEqual(
            SHARDED.format_swift_testing_func_id("foo", "pair: (Int, String), map: [String: Int]"),
            "foo(pair:map:)",
        )

    def test_build_shards_preserves_lossless_catchall_invariant(self):
        explicit, catchall_skips = SHARDED.build_shards(ROOT / "whitenoise-iosTests", 4)
        self.assertEqual(len(explicit), 3)
        # Explicit shards must be non-empty and pairwise disjoint.
        seen = set()
        for shard in explicit:
            self.assertGreater(len(shard), 0)
            for item in shard:
                self.assertNotIn(item, seen, f"duplicate shard item: {item}")
                seen.add(item)
        # Catch-all skip list must equal the exact union of explicit shards.
        self.assertEqual(set(catchall_skips), seen)
        self.assertEqual(len(catchall_skips), len(seen))
        # AppStateBootstrapTests must be split across explicit shards (not kept monolithic).
        for shard in explicit:
            asb_items = [item for item in shard if "/AppStateBootstrapTests/" in item]
            self.assertGreater(len(asb_items), 10)

    def test_select_simulators_prefers_newest_runtime_and_booted_first(self):
        payload = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-26-0": [
                    {"name": "iPhone 16", "udid": "OLD-1", "isAvailable": True, "state": "Booted"},
                ],
                "com.apple.CoreSimulator.SimRuntime.iOS-27-2": [
                    {"name": "iPhone 18 Pro", "udid": "NEW-S1", "isAvailable": True, "state": "Shutdown"},
                    {"name": "iPhone 17", "udid": "NEW-B1", "isAvailable": True, "state": "Booted"},
                    {"name": "iPhone Air", "udid": "NEW-S2", "isAvailable": True, "state": "Shutdown"},
                    {"name": "iPad Pro", "udid": "IPAD", "isAvailable": True, "state": "Booted"},
                ],
            }
        }
        selected = SHARDED.select_simulators(payload, 2)
        self.assertEqual([s["udid"] for s in selected], ["NEW-B1", "NEW-S1"])

    def test_find_staging_xctestrun_ignores_production_and_picks_newest(self):
        with tempfile.TemporaryDirectory() as tmp:
            products = pathlib.Path(tmp)
            prod = products / "Whitenoise (Production)_iphonesimulator27.3-arm64.xctestrun"
            prod.write_text("prod", encoding="utf-8")
            self.assertIsNone(SHARDED.find_staging_xctestrun(products))

            older = products / "Whitenoise (Staging)_iphonesimulator27.2-arm64.xctestrun"
            newer = products / "Whitenoise (Staging)_iphonesimulator27.3-arm64.xctestrun"
            older.write_text("old", encoding="utf-8")
            newer.write_text("new", encoding="utf-8")
            os.utime(older, (1000, 1000))
            os.utime(newer, (2000, 2000))
            self.assertEqual(SHARDED.find_staging_xctestrun(products), newer)


if __name__ == "__main__":
    unittest.main()
