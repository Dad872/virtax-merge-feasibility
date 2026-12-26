"""Ten independently specified edit histories and exact expected results.

The final column is the expected output, never computed by the merger.
None means no edit. The clean tree also exercises the shared regression fixture.
"""
from dataclasses import dataclass
from pathlib import Path
import sys


@dataclass(frozen=True)
class Trial:
    name: str
    path: str
    ancestor: bytes
    target: bytes | None
    left: bytes | None
    right: bytes | None
    expected: bytes
    # Intentionally omit a specific compatible change after a successful merge.
    lost: bytes
    fault: str


TRIALS = (
    Trial("three-lines", "service.conf",
          b"port=80\nworkers=2\ncache=16\n", b"port=81\nworkers=2\ncache=16\n",
          b"port=80\nworkers=3\ncache=16\n", b"port=80\nworkers=2\ncache=32\n",
          b"port=81\nworkers=3\ncache=32\n", b"port=81\nworkers=2\ncache=32\n", "inventory"),
    Trial("prepend-and-append", "notes.md",
          b"alpha\nbeta\n", b"header\nalpha\nbeta\n", b"alpha\nbeta\nfooter\n",
          b"alpha\nBETA\n", b"header\nalpha\nBETA\nfooter\n", b"header\nalpha\nBETA\n", "core"),
    Trial("delete-and-edit", "tasks.txt",
          b"old\nkeep\nlater\n", b"keep\nlater\n", b"old\nkeep\nlater!\n",
          b"old\nkeep\nlater\nnew\n", b"keep\nlater!\nnew\n", b"old\nkeep\nlater!\nnew\n", "stale"),
    Trial("identical-insert", "list.txt",
          b"one\ntwo\n", b"one\nmid\ntwo\n", b"one\nmid\ntwo\n", b"one\nTWO\n",
          b"one\nmid\nTWO\n", b"one\nTWO\n", "inventory"),
    Trial("utf8-no-final-newline", "locale.txt",
          "café\nhello\nend".encode(), "café\nbonjour\nend".encode(),
          "café\nhello\nfin".encode(), "thé\nhello\nend".encode(),
          "thé\nbonjour\nfin".encode(), "café\nbonjour\nfin".encode(), "core"),
    Trial("crlf", "server.env",
          b"A=0\r\nB=0\r\nC=0\r\n", b"A=0\r\nB=1\r\nC=0\r\n", b"A=0\r\nB=0\r\nC=2\r\n",
          b"A=3\r\nB=0\r\nC=0\r\n", b"A=3\r\nB=1\r\nC=2\r\n", b"A=3\r\nB=0\r\nC=2\r\n", "stale"),
    Trial("nested-path", "src/feature flags.ini",
          b"red\nblue\ngreen\n", b"red\nblue\ngreen\nwhite\n", b"red\nnavy\ngreen\n",
          b"red\nblue\n", b"red\nnavy\nwhite\n", b"red\nblue\nwhite\n", "inventory"),
    Trial("binary-change", "asset.dat",
          b"\x00\x80\xff", None, b"\x00\x80\xfa", None, b"\x00\x80\xfa", b"\x00\x80\xff", "core"),
    Trial("empty-file", "empty.txt",
          b"", None, None, b"populated\n", b"populated\n", b"", "stale"),
    Trial("multi-hunk", "routes.txt",
          b"a\nb\nc\nd\ne\nf\n", b"A\nb\nc\nd\ne\nF\n", b"a\nB\nc\nd\nE\nf\n",
          b"a\nb\nC\nD\ne\nf\n", b"A\nB\nC\nD\nE\nF\n", b"A\nB\nC\nD\ne\nF\n", "inventory"),
)


def get_trial(number):
    if not 1 <= number <= len(TRIALS):
        raise ValueError("invalid trial")
    return TRIALS[number - 1]


def omit_edit(root, number):
    trial = get_trial(number)
    path = Path(root) / trial.path
    if path.read_bytes() != trial.expected or trial.lost == trial.expected:
        raise ValueError("wrong mutation precondition")
    path.write_bytes(trial.lost)
    if path.read_bytes() != trial.lost:
        raise ValueError("mutation failed")


if __name__ == "__main__":
    command, number, *args = sys.argv[1:]
    trial = get_trial(int(number))
    if command == "mutate":
        omit_edit(args[0], int(number))
    elif command == "fault":
        print(trial.fault)
    elif command == "describe":
        print(f"Trial {number}: {trial.name}, {trial.path}, failure={trial.fault}")
    else:
        raise ValueError("unknown trial command")
