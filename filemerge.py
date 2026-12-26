"""Three-way project merge for a target and two donors sharing one ancestor.

The snapshot format is private to the runner. It contains file content, never
process checkpoints. Only the CLI's conflict summary is suitable for display.
"""
import argparse
import difflib
import json
import os
from pathlib import Path, PurePosixPath
import stat
import tempfile

BRANCHES = ("target", "left", "right")
MAX_BYTES = 16 * 1024 * 1024
MAX_FILES = 4096
MAX_LINES = 4000


def snapshot(root):
    root = Path(root)
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError("project root must be a real directory")
    tree = {}
    total = 0

    def walk(directory):
        nonlocal total
        for path in sorted(directory.iterdir()):
            key = path.relative_to(root).as_posix()
            info = path.lstat()
            mode = stat.S_IMODE(info.st_mode)
            if mode & 0o7000 or len(tree) >= MAX_FILES:
                raise ValueError("unsupported mode or project too large")
            if stat.S_ISDIR(info.st_mode):
                tree[key] = {"mode": mode, "kind": "dir"}
                walk(path)
            elif stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
                total += info.st_size
                if total > MAX_BYTES:
                    raise ValueError("project exceeds size limit")
                tree[key] = {"mode": mode, "kind": "file", "data": path.read_bytes().hex()}
            else:
                raise ValueError("unsupported link or special file")

    walk(root)
    return tree


def changed_values(base, values):
    distinct = []
    for value in values:
        if value != base and value not in distinct:
            distinct.append(value)
    return distinct


def overlaps(a, b):
    # Distinct insertions at the same boundary are ambiguous. Inserting at
    # either end of a replacement has an unambiguous position outside it.
    i, j, _ = a
    k, l, _ = b
    if i == j and k == l:
        return i == k
    if i == j:
        return k < i < l
    if k == l:
        return i < k < j
    return max(i, k) < min(j, l)


def merge_text(base, versions):
    """Compute every branch's edits against the same base, never a moving base."""
    try:
        strings = [bytes.fromhex(v).decode("utf-8") for v in (base, *versions)]
    except UnicodeDecodeError:
        return base, [{"reason": "binary-content"}]
    if any("\0" in s for s in strings):
        return base, [{"reason": "binary-content"}]
    lines = [s.splitlines(keepends=True) for s in strings]
    old = lines[0]
    if any(len(v) > MAX_LINES for v in lines):
        return base, [{"reason": "text-limit"}]
    changes = {}
    for branch, new in zip(BRANCHES, lines[1:]):
        if old == new:
            continue
        for tag, i, j, k, l in difflib.SequenceMatcher(None, old, new, autojunk=False).get_opcodes():
            if tag == "replace" and j - i == l - k:
                # Equal-length adjacent edits can be reconciled line by line.
                for offset, line in enumerate(new[k:l]):
                    start = i + offset
                    changes.setdefault((start, start + 1, (line,)), []).append(branch)
            elif tag != "equal":
                changes.setdefault((i, j, tuple(new[k:l])), []).append(branch)
    rejected = set()
    conflicts = []
    edits = sorted(changes)
    for n, a in enumerate(edits):
        for b in edits[n+1:]:
            if b[0] > a[1]:
                break
            if overlaps(a, b):
                rejected.update((a, b))
    for edit in sorted(rejected):
        i, j, replacement = edit
        conflicts.append({"reason": "overlapping-text", "branches": changes[edit],
                          "base_range": [i, j], "replacement": "".join(replacement)})
    # Keep every compatible hunk in a review-only preview. Conflicting lines
    # retain their ancestor text until a human resolves the alternatives.
    output = old.copy()
    for i, j, replacement in reversed(edits):
        if (i, j, replacement) not in rejected:
            output[i:j] = replacement
    return "".join(output).encode("utf-8").hex(), conflicts


def merge_entry(base, versions):
    edits = changed_values(base, versions)
    if not edits:
        return base, []
    if len(edits) == 1:
        return edits[0], []
    if None in edits:
        return base, [{"reason": "delete-modify"}]
    if base is None:
        return None, [{"reason": "add-add"}]
    if any(v["kind"] != base["kind"] for v in edits):
        return base, [{"reason": "type-change"}]
    result = base.copy()
    conflicts = []
    modes = changed_values(base["mode"], [v["mode"] for v in versions])
    if len(modes) > 1:
        conflicts.append({"reason": "permissions"})
    elif modes:
        result["mode"] = modes[0]
    if base["kind"] == "file":
        versions_data = [v["data"] for v in versions]
        contents = changed_values(base["data"], versions_data)
        if len(contents) > 1:
            result["data"], problems = merge_text(base["data"], versions_data)
            conflicts.extend(problems)
        elif contents:
            result["data"] = contents[0]
    return result, conflicts


def plan(ancestor, target, left, right):
    trees = (target, left, right)
    paths = sorted(set().union(ancestor, *trees))
    merged, conflicts = {}, []
    for path in paths:
        old = ancestor.get(path)
        versions = [t.get(path) for t in trees]
        entry, issues = merge_entry(old, versions)
        if entry is not None:
            merged[path] = entry
        if issues:
            conflicts.append({"path": path, "issues": issues, "base": old,
                              "alternatives": dict(zip(BRANCHES, versions))})
    for path in merged:
        parent = PurePosixPath(path).parent.as_posix()
        if parent != "." and merged.get(parent, {}).get("kind") != "dir":
            conflicts.append({"path": path, "issues": [{"reason": "parent-changed"}]})
    return {"tree": merged, "conflicts": conflicts}


def materialize(root, tree):
    """Construct a new tree in an empty directory. Never follow symlinks."""
    dirs = []
    for key, entry in sorted(tree.items()):
        path = PurePosixPath(key)
        if path.is_absolute() or ".." in path.parts or path.as_posix() != key or key == ".":
            raise ValueError("invalid relative path")
        destination = root / key
        if destination.parent != root and destination.parent not in dirs:
            raise ValueError("parent is missing or not a directory")
        mode = entry["mode"]
        if type(mode) is not int or not 0 <= mode <= 0o777:
            raise ValueError("invalid permission bits")
        if entry["kind"] == "dir":
            destination.mkdir(mode=0o700)
            dirs.append(destination)
        elif entry["kind"] == "file":
            with destination.open("xb") as output:
                output.write(bytes.fromhex(entry["data"]))
            destination.chmod(mode)
        else:
            raise ValueError("invalid entry type")
    for folder in reversed(dirs):
        folder.chmod(tree[folder.relative_to(root).as_posix()]["mode"])


def apply(root, report):
    if report["conflicts"]:
        raise ValueError("unresolved conflicts")
    root = Path(root)
    if snapshot(root) != report["target"]:
        raise ValueError("target drifted from merge input")
    # The caller supplies a disposable VM. A failed swap or verification
    # disqualifies that VM and the original remains on its own disk.
    with tempfile.TemporaryDirectory(dir=root.parent) as scratch:
        new = Path(scratch) / "new"
        old = Path(scratch) / "old"
        new.mkdir()
        materialize(new, report["tree"])
        new.chmod(stat.S_IMODE(root.stat().st_mode))
        if snapshot(new) != report["tree"]:
            raise ValueError("staging verification failed")
        root.rename(old)
        try:
            new.rename(root)
        except OSError:
            old.rename(root)
            raise


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="action", required=True)
    for command in ("snapshot", "apply"):
        sub.add_parser(command).add_argument("root")
    build = sub.add_parser("plan")
    build.add_argument("inputs", nargs=4, type=Path)
    build.add_argument("report", type=Path)
    args = parser.parse_args()
    if args.action == "snapshot":
        print(json.dumps(snapshot(args.root), sort_keys=True))
    elif args.action == "plan":
        inputs = [json.loads(path.read_text()) for path in args.inputs]
        report = plan(*inputs)
        report["target"] = inputs[1]
        with args.report.open("x") as output:
            json.dump(report, output, sort_keys=True)
        if report["conflicts"]:
            for conflict in report["conflicts"]:
                reasons = sorted({item["reason"] for item in conflict["issues"]})
                print("CONFLICT", json.dumps(conflict["path"]), ",".join(reasons))
            return 2
    else:
        import sys
        apply(args.root, json.load(sys.stdin))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
