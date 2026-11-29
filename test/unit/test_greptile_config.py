import fnmatch
import json
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
GREPTILE_DIR = ROOT / ".greptile"
CONFIG_PATH = GREPTILE_DIR / "config.json"
FILES_PATH = GREPTILE_DIR / "files.json"

ALLOWED_SEVERITIES = {"low", "medium", "high"}
ALLOWED_COMMENT_TYPES = {"syntax", "logic", "style"}
ALLOWED_AUTO_REVIEW = {"open", "push", "rebase"}
ALLOWED_EFFORT = {"base", "plus", "apex", "auto"}


def _tracked_files():
    out = subprocess.check_output(
        ["git", "-C", str(ROOT), "ls-files", "-z"],
        text=True,
    )
    return [p for p in out.split("\0") if p and (ROOT / p).is_file()]


def _match_segments(pat_parts, path_parts):
    if not pat_parts:
        return not path_parts
    head, tail = pat_parts[0], pat_parts[1:]
    if head == "**":
        return _match_segments(tail, path_parts) or (
            bool(path_parts) and _match_segments(pat_parts, path_parts[1:])
        )
    if not path_parts:
        return False
    return fnmatch.fnmatchcase(path_parts[0], head) and _match_segments(tail, path_parts[1:])


def _scope_matches_any_tracked(pattern, tracked):
    pat_parts = pattern.split("/")
    return any(_match_segments(pat_parts, p.split("/")) for p in tracked)


class TestGreptileConfig(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tracked = _tracked_files()
        cls.tracked_set = set(cls.tracked)

    def _assert_valid_scope_list(self, scope, owner):
        self.assertIsInstance(scope, list, f"{owner}: scope must be a list")
        self.assertGreater(len(scope), 0, f"{owner}: scope must not be empty")
        for pattern in scope:
            self.assertIsInstance(pattern, str, f"{owner}: scope entry must be a string")
            self.assertTrue(pattern.strip(), f"{owner}: empty scope pattern")
            self.assertFalse(pattern.startswith("/"), f"{owner}: absolute scope {pattern!r}")
            self.assertNotIn("..", pattern.split("/"), f"{owner}: parent traversal in {pattern!r}")
            self.assertTrue(
                _scope_matches_any_tracked(pattern, self.tracked),
                f"{owner}: scope {pattern!r} matches no tracked file",
            )

    def test_config_json_valid_and_rules_scoped_to_tracked_files(self):
        self.assertTrue(CONFIG_PATH.is_file(), f"Missing {CONFIG_PATH}")
        data = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
        self.assertIsInstance(data, dict)

        strictness = data.get("strictness")
        self.assertIs(type(strictness), int, "strictness must be an integer")
        self.assertIn(strictness, {1, 2, 3})

        comment_types = data.get("commentTypes")
        self.assertIsInstance(comment_types, list)
        self.assertGreater(len(comment_types), 0)
        for ct in comment_types:
            self.assertIsInstance(ct, str)
            self.assertIn(ct, ALLOWED_COMMENT_TYPES)

        auto_review = data.get("autoReview")
        self.assertIsInstance(auto_review, list)
        for ev in auto_review:
            self.assertIsInstance(ev, str)
            self.assertIn(ev, ALLOWED_AUTO_REVIEW)

        if "effort" in data:
            self.assertIsInstance(data["effort"], str)
            self.assertIn(data["effort"], ALLOWED_EFFORT)

        for flag in ("statusCheck", "fixWithAI"):
            if flag in data:
                self.assertIs(type(data[flag]), bool, f"{flag} must be a boolean")

        if "ignorePatterns" in data:
            ignore = data["ignorePatterns"]
            self.assertIsInstance(ignore, str)
            lines = [line.strip() for line in ignore.splitlines() if line.strip()]
            self.assertGreater(len(lines), 0)
            self.assertNotIn("**", lines)
            self.assertNotIn("*", lines)

        for section in ("summarySection", "issuesTableSection", "confidenceScoreSection", "sequenceDiagramSection"):
            if section in data:
                obj = data[section]
                self.assertIsInstance(obj, dict, f"{section} must be an object")
                for k, v in obj.items():
                    self.assertIs(type(v), bool, f"{section}.{k} must be a boolean")

        instructions = data.get("instructions")
        self.assertIsInstance(instructions, str)
        self.assertTrue(instructions.strip())

        if "context" in data:
            ctx = data["context"]
            self.assertIsInstance(ctx, dict)
            repos = ctx.get("repos", [])
            self.assertIsInstance(repos, list)
            for repo in repos:
                self.assertIsInstance(repo, str)
                self.assertRegex(repo, r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")

        rules = data.get("rules")
        self.assertIsInstance(rules, list)
        self.assertGreater(len(rules), 0)

        seen_ids = set()
        for entry in rules:
            self.assertIsInstance(entry, dict)
            rid = entry.get("id")
            self.assertIsInstance(rid, str)
            self.assertRegex(rid, r"^[a-z0-9-]+$")
            self.assertNotIn(rid, seen_ids, f"Duplicate rule id: {rid}")
            seen_ids.add(rid)

            rule_text = entry.get("rule")
            self.assertIsInstance(rule_text, str)
            self.assertTrue(rule_text.strip(), f"Empty rule text: {rid}")

            severity = entry.get("severity")
            self.assertIsInstance(severity, str)
            self.assertIn(severity, ALLOWED_SEVERITIES, f"Bad severity on {rid}")

            if "enabled" in entry:
                self.assertIs(type(entry["enabled"]), bool, f"{rid}: enabled must be a boolean")
            if "scope" in entry:
                self._assert_valid_scope_list(entry["scope"], f"rule {rid!r}")

    def test_files_json_valid_and_covers_all_docs(self):
        self.assertTrue(FILES_PATH.is_file(), f"Missing {FILES_PATH}")
        data = json.loads(FILES_PATH.read_text(encoding="utf-8"))
        self.assertIsInstance(data, dict)
        entries = data.get("files")
        self.assertIsInstance(entries, list)
        self.assertGreater(len(entries), 0)

        seen_paths = set()
        for entry in entries:
            self.assertIsInstance(entry, dict)
            rel = entry.get("path")
            self.assertIsInstance(rel, str)
            self.assertFalse(rel.startswith("/"), f"Absolute path: {rel!r}")
            self.assertNotIn("..", rel.split("/"), f"Parent traversal in path: {rel!r}")
            self.assertNotIn(rel, seen_paths, f"Duplicate files.json path: {rel}")
            seen_paths.add(rel)

            self.assertIn(rel, self.tracked_set, f"files.json path is not a tracked file: {rel}")
            desc = entry.get("description")
            self.assertIsInstance(desc, str)
            self.assertTrue(desc.strip(), f"Missing description for {rel}")

            if "scope" in entry:
                self._assert_valid_scope_list(entry["scope"], f"files.json {rel!r}")

        expected_docs = {
            p for p in self.tracked if p == "README.md" or (p.startswith("docs/") and p.endswith(".md"))
        }
        missing = sorted(expected_docs - seen_paths)
        self.assertEqual(missing, [], f"Docs missing from .greptile/files.json: {missing}")


if __name__ == "__main__":
    unittest.main()
