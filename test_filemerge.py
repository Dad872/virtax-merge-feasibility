import tempfile
import unittest
from unittest.mock import patch
from pathlib import Path

import cases
import filemerge
from trials import TRIALS, omit_edit


def entry(data, mode=0o644):
    return {"kind": "file", "data": data.hex(), "mode": mode}


class MergeTests(unittest.TestCase):
    def test_all_trial_oracles_and_mutations(self):
        for number, trial in enumerate(TRIALS, 1):
            with self.subTest(trial=trial.name), patch.dict("os.environ", TRIAL=str(number)):
                for case in ("clean", "blocked"):
                    trees = [cases.expected_tree(role, case) for role in ("ancestor", "target", "left", "right")]
                    report = filemerge.plan(*trees)
                    cases.verify(report, case)
                    report["tree"][trial.path]["data"] = trial.lost.hex()
                    with self.assertRaisesRegex(ValueError, "differ from oracle"):
                        cases.verify(report, case)

    def test_fixtures_and_conflict_refusal(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for role in ("ancestor", "target", "left", "right"):
                (root / role).mkdir()
                cases.populate(root / role, role)
            for case in ("blocked", "clean"):
                trees = [filemerge.snapshot(root / role / case)
                         for role in ("ancestor", "target", "left", "right")]
                report = filemerge.plan(*trees)
                report["target"] = trees[1]
                cases.verify(report, case)
                target = root / "target" / case
                if case == "blocked":
                    with self.assertRaisesRegex(ValueError, "unresolved"):
                        filemerge.apply(target, report)
                    self.assertEqual(filemerge.snapshot(target), trees[1])
                else:
                    filemerge.apply(target, report)
                    self.assertEqual(filemerge.snapshot(target), cases.expected_tree("expected", case))
                for role, tree in zip(("ancestor", "left", "right"), (trees[0], trees[2], trees[3])):
                    self.assertEqual(filemerge.snapshot(root / role / case), tree)

    def test_adjacent_edits_without_final_newline(self):
        base = {"f": entry(b"a\nb\nc")}
        result = filemerge.plan(base, {"f": entry(b"A\nb\nc")},
                                {"f": entry(b"a\nB\nc")}, {"f": entry(b"a\nb\nC")})
        self.assertEqual(result["tree"]["f"], entry(b"A\nB\nC"))
        self.assertFalse(result["conflicts"])

    def test_same_edit_once_and_disjoint_changes(self):
        base = {"f": entry(b"a\nb\n")}
        edited = {"f": entry(b"insert\na\nb\n")}
        result = filemerge.plan(base, edited, edited, {"f": entry(b"a\nB\n")})
        self.assertEqual(result["tree"]["f"], entry(b"insert\na\nB\n"))
        self.assertFalse(result["conflicts"])

    def test_conflicts(self):
        base = {"f": entry(b"a\nb\n")}
        for left, right, reason in (
            ({"f": entry(b"X\na\nb\n")}, {"f": entry(b"Y\na\nb\n")}, "overlapping-text"),
            ({}, {"f": entry(b"changed")}, "delete-modify"),
            ({"f": entry(b"a\nb\n", 0o600)}, {"f": entry(b"a\nb\n", 0o755)}, "permissions"),
            ({"f": entry(b"\x00a")}, {"f": entry(b"\x00b")}, "binary-content"),
        ):
            with self.subTest(reason=reason):
                result = filemerge.plan(base, base, left, right)
                self.assertEqual(result["conflicts"][0]["issues"][0]["reason"], reason)
        result = filemerge.plan({}, {}, {"x": entry(b"A")}, {"x": entry(b"B")})
        self.assertEqual(result["conflicts"][0]["issues"][0]["reason"], "add-add")

    def test_deleted_directory_and_new_child_conflict(self):
        base = {"d": {"kind": "dir", "mode": 0o755}}
        right = {**base, "d/new": entry(b"new")}
        result = filemerge.plan(base, base, {}, right)
        self.assertEqual(result["conflicts"][0]["issues"][0]["reason"], "parent-changed")

    def test_drift_and_path_escape_are_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "project"
            path.mkdir()
            report = {"target": {}, "tree": {"../escape": entry(b"bad")}, "conflicts": []}
            with self.assertRaisesRegex(ValueError, "invalid relative"):
                filemerge.apply(path, report)
            self.assertFalse((Path(tmp) / "escape").exists())
            (path / "local").write_bytes(b"uncommitted")
            with self.assertRaisesRegex(ValueError, "drifted"):
                filemerge.apply(path, report)
            self.assertEqual((path / "local").read_bytes(), b"uncommitted")

    def test_reject_links(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            (path / "link").symlink_to("missing")
            with self.assertRaisesRegex(ValueError, "link"):
                filemerge.snapshot(path)


if __name__ == "__main__":
    unittest.main()
