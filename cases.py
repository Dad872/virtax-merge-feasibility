"""Fixed inputs and independent expected outputs for the Virtax experiment."""
import json
import os
from pathlib import Path
import sys

from trials import get_trial


def files(role, case):
    base = {
        "config.ini": b"port=8000\n[cache]\nsize=64\n[log]\nlevel=info\n[workers]\ncount=2\n",
        "src/main.py": b"def add(a, b):\n    return a + b\n\ndef mul(a, b):\n    return a * b\n",
        "obsolete.txt": b"remove this\n",
        "logo.bin": b"\0BASE",
        "keep.txt": b"preserve\n",
        "notes.txt": b"one\ntwo\nthree\n",
        "README.md": b"hello\n",
    }
    versions = {
        "ancestor": {},
        "target": {
            "config.ini": b"port=9000\n[cache]\nsize=64\n[log]\nlevel=debug\n[workers]\ncount=2\n",
            "src/main.py": b"def add(a, b):\n    return int(a) + int(b)\n\ndef mul(a, b):\n    return a * b\n",
            "target.txt": b"target\n",
        },
        "left": {
            "config.ini": b"port=8000\n[cache]\nsize=128\n[log]\nlevel=info\n[workers]\ncount=2\n",
            "src/main.py": b"def add(a, b):\n    return a + b\n\ndef mul(a, b):\n    return int(a) * int(b)\n",
            "obsolete.txt": None,
            "logo.bin": b"\0LEFT",
            "notes.txt": b"one\nleft\ntwo\nthree\n",
            "README.md": b"hello\nshared\n",
            "src/left.txt": b"left\n",
        },
        "right": {
            "config.ini": b"port=8000\n[cache]\nsize=64\n[log]\nlevel=info\n[workers]\ncount=4\n",
            "notes.txt": b"one\ntwo\nthree\nright\n",
            "README.md": b"hello\nshared\n",
            "web/index.html": b"<p>right</p>\n",
            "right.txt": b"right\n",
        },
        "expected": {
            "config.ini": b"port=9000\n[cache]\nsize=128\n[log]\nlevel=debug\n[workers]\ncount=4\n",
            "src/main.py": b"def add(a, b):\n    return int(a) + int(b)\n\ndef mul(a, b):\n    return int(a) * int(b)\n",
            "obsolete.txt": None, "logo.bin": b"\0LEFT",
            "notes.txt": b"one\nleft\ntwo\nthree\nright\n",
            "README.md": b"hello\nshared\n",
            "src/left.txt": b"left\n", "target.txt": b"target\n",
            "web/index.html": b"<p>right</p>\n", "right.txt": b"right\n",
        },
    }
    base.update(versions[role])
    if case == "blocked":
        if role == "left":
            base["config.ini"] = base["config.ini"].replace(b"level=info", b"level=warn")
        if role == "right":
            base["logo.bin"] = b"\0RIGHT"
            base["obsolete.txt"] = b"edited instead\n"
        if role == "expected":
            # The private preview preserves compatible edits. The three
            # unresolved regions retain their ancestor values.
            base["config.ini"] = base["config.ini"].replace(b"level=debug", b"level=info")
            base["logo.bin"] = b"\0BASE"
            base["obsolete.txt"] = b"remove this\n"
    number = os.environ.get("TRIAL")
    if number:
        trial = get_trial(int(number))
        edit = getattr(trial, role)
        base[trial.path] = trial.ancestor if edit is None else edit
    return {k: v for k, v in base.items() if v is not None}


def expected_tree(role, case):
    tree = {}
    for name, data in files(role, case).items():
        if "/" in name:
            tree[name.split("/")[0]] = {"kind": "dir", "mode": 0o755}
        executable = name == "src/main.py" and role in ("right", "expected")
        tree[name] = {"kind": "file", "mode": 0o755 if executable else 0o644,
                      "data": data.hex()}
    return tree


def populate(root, role):
    for case in ("clean", "blocked"):
        directory = root / case
        directory.mkdir(exist_ok=True)
        tree = expected_tree(role, case)
        for old in directory.rglob("*"):
            if old.is_file() and old.relative_to(directory).as_posix() not in tree:
                old.unlink()
        for key, item in sorted(tree.items()):
            path = directory / key
            if item["kind"] == "dir":
                path.mkdir(exist_ok=True)
            else:
                path.write_bytes(bytes.fromhex(item["data"]))
            path.chmod(item["mode"])


def verify(report, case):
    expected = expected_tree("expected", case)
    if report["tree"] != expected:
        raise ValueError("file contents, modes or paths differ from oracle")
    found = {item["path"]: {v["reason"] for v in item["issues"]} for item in report["conflicts"]}
    expected_conflicts = {} if case == "clean" else {
        "config.ini": {"overlapping-text"}, "logo.bin": {"binary-content"},
        "obsolete.txt": {"delete-modify"},
    }
    if found != expected_conflicts:
        raise ValueError("conflict set differs from oracle")
    if case == "blocked":
        comparison = next(item for item in report["conflicts"] if item["path"] == "config.ini")
        alternatives = {v["replacement"] for v in comparison["issues"]}
        if alternatives != {"level=debug\n", "level=warn\n"}:
            raise ValueError("conflicting text alternatives lost")
    print(f"{case}: exact oracle match for {len(expected)} entries and {len(found)} conflicts")


if __name__ == "__main__":
    command, role, arg = sys.argv[1:]
    if command == "populate":
        populate(Path(arg), role)
    elif command == "verify":
        verify(json.loads(Path(arg).read_text()), role)
    elif command == "expected":
        print(json.dumps(expected_tree(role, arg), sort_keys=True))
    else:
        raise SystemExit("unknown fixture command")
