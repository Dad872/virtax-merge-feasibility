"""Only emit known stage names and diagnostic categories, never raw guest logs."""
from pathlib import Path
import re
import sys

s = Path(sys.argv[1]).read_text(errors="replace")
for line in s.splitlines():
    if re.fullmatch(r"(Checkpointing |Checkpoint verified for |Restoring |Restored )(left|right)( on join-candidate)?", line):
        print(line)
    if "Error (" in line:
        match = re.search(r"Error \((?:criu/)?([a-z0-9_-]+\.c:\d+)\)", line)
        if match:
            print("CRIU", match[1])
    if re.search(r"Error|failed|[Ww]arn|[Cc]annot|[Uu]nable|[Ee]rror|[Ee]xception|[Rr]efused", line):
        terms = ("external", "socket", "unix", "ipc", "shmem", "sysv", "shared", "file", "lock",
                 "deleted", "inotify", "epoll", "eventfd", "namespace", "process", "mount",
                 "pipe", "tty", "size", "link", "inode", "permission", "exists", "missing",
                 "unsupported", "connection", "refused", "failed", "denied", "address", "bind",
                 "memory", "map", "fd", "open", "restore", "dump", "task", "not found",
                 "not supported", "no such", "different", "invalid", "timeout", "not permitted",
                 "peer", "wrong", "not connected", "unable", "can't", "cannot", "mismatch",
                 "data", "postgres", "redis", "root", "network", "device", "file system",
                 "semaphore", "pid", "cgroup", "orphan", "connected", "unlinked", "restart",
                 "error", "not a", "not set", "anon", "bind", "file descriptor", "pidfd")
        print("categories:", ", ".join(term for term in terms if term in line.lower()))
