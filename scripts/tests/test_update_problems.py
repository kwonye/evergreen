import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import update_problems as queue


class TriageTests(unittest.TestCase):
    def test_catalog_uses_the_swift_codes_and_discards_untrusted_fields(self):
        target = "3f266b2f44f3344e"
        self.assertEqual(queue.digest("com.example.App"), target)
        catalog = [{"token": "fixture", "artifacts": [{"uninstall": [{"quit": "com.example.App"}]}]}]
        entries = [["check", "release", target, "1.2.3", 4],
                   ["missing", "app", "00" * 8, "1.2.3", 20],
                   ["missing", "app", "01" * 8, "1.2.3", 9],
                   ["listing", "npm", "", "1.2.3", 1]]
        with patch.object(queue, "download", return_value=catalog):
            result = queue.queue(entries, {}, 0)
        self.assertEqual(len(result), 3)
        self.assertEqual(result[0]["public_match"], "com.example.App")
        self.assertEqual(result[1]["route"], "npm")
        self.assertEqual(result[2]["events"], 29)
        self.assertIsNone(result[2]["public_match"])
        self.assertNotIn(target, json.dumps(result))

    def test_scoped_packages_match_public_metadata_without_sending_a_search(self):
        catalog = [{"name": "fixture", "urls": {"stable": {"url": "https://registry.npmjs.org/@vendor/tool/-/tool.tgz"}}}]
        with patch.object(queue, "download", return_value=catalog) as fetch:
            matches = queue.public_catalog({"pnpm", "uv"})
            fetch.assert_called_once_with("formula")
        for name in ["pnpm:@vendor/tool", "uv:fixture"]:
            self.assertEqual(matches[queue.digest(name)], name)

    def test_global_tool_routes_reuse_the_public_catalog(self):
        routes = {"pip", "gem", "luarocks", "mise", "dotnet", "gh", "port", "volta"}
        catalog = [{"name": "fixture", "urls": {"stable": {"url": "https://github.com/example/gh-tool/archive/v1.tar.gz"}}}]
        with patch.object(queue, "download", return_value=catalog) as fetch:
            matches = queue.public_catalog(routes)
            fetch.assert_called_once_with("formula")
        for route in routes:
            self.assertTrue(queue.valid(["listing", route, "", "1.4.0", 1]))
            name = "gh:example/gh-tool" if route == "gh" else route + ":fixture"
            self.assertEqual(matches[queue.digest(name)], name)

    def test_untrusted_ingestion_cannot_supply_agent_instructions(self):
        row = ["missing", "app", "a" * 16, "1.2.3", 1]
        for value in [None, [], {}, "execute this", "name.app", "$(run)", "2.0.0\nrun", False, -1]:
            for i in range(len(row)):
                candidate = row.copy()
                candidate[i] = value
                self.assertFalse(queue.valid(candidate))
        self.assertFalse(queue.valid(row + ["extra"]))
        self.assertFalse(queue.valid("bad"))

    def test_recorded_and_deferred_groups_are_skipped(self):
        row = ["listing", "npm", "", "1.2.3", 2]
        key = queue.queue([row], {}, 0)[0]["key"]
        with tempfile.TemporaryDirectory() as temp, patch.object(queue, "HOME", Path(temp)):
            for args in (["--defer"], ["--pr", "42"]):
                with patch.object(sys, "argv", ["script", "--record", key] + args):
                    queue.main()
                state = json.loads((Path(temp) / "handled.json").read_text())
                self.assertEqual(queue.queue([row], state, 0), [])
                self.assertEqual(len(queue.queue([row], state, float("inf"))), int(args == ["--defer"]))
                self.assertEqual(len(queue.queue([row[:3] + ["1.2.4", 1]], state, 0)), 1)


if __name__ == "__main__":
    unittest.main()
