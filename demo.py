"""Record the live, filtered Virtax run on a fresh virtual display."""
import os
from pathlib import Path
import queue
import re
import subprocess
import sys
import threading
import tkinter as tk

events = queue.Queue()
out = Path("evidence")
out.mkdir(exist_ok=True)
root = tk.Tk()
root.geometry("1440x810+0+0")
root.overrideredirect(True)
canvas = tk.Canvas(root, width=1440, height=810, bg="#0a1422", highlightthickness=0)
canvas.pack()
ink, muted, green, amber = "#f0f6ff", "#afc5db", "#5de3bb", "#ffcd75"


def text(x, y, value, size=22, color=ink, font="DejaVu Sans", weight="normal"):
    canvas.create_text(x, y, text=value, fill=color, anchor="nw", font=(font, -size, weight))


def screen(title, subtitle, rows, color=green):
    canvas.delete("all")
    text(72, 44, "VIRTAX   /   LIVE PROJECT MERGE", 21, green, weight="bold")
    text(1030, 44, "Virtax 0.1.21     •     KVM     •     Debian EFI", 17, muted)
    canvas.create_line(72, 94, 1368, 94, fill="#344a62", width=2)
    text(72, 129, title, 45, ink, weight="bold")
    text(75, 212, subtitle, 25, muted)
    canvas.create_rectangle(72, 290, 1368, 690, fill="#101f30", outline="#2e435b")
    for index, row in enumerate(rows):
        text(104, 322 + index * 62, row, 23, color if index == 0 else ink, "DejaVu Sans Mono")
    text(74, 742, "Dad872 / virtax-merge-feasibility", 20, muted)
    text(1030, 742, "GitHub Actions   /   " + os.environ["GITHUB_RUN_ID"], 20, muted)
    root.update_idletasks()


def stream():
    with (out / "run.log").open("w") as log:
        for line in sys.stdin:
            if line.startswith("::"):
                continue
            log.write(line)
            log.flush()
            print(line, end="", flush=True)
            events.put(line.strip())
    events.put(None)


recorder = None
seen = set()
state = {}


def show(line):
    global recorder
    if line == "CRIU check passed":
        screen("Can two running branches become one?",
               "We fork a live machine, change the project in parallel and keep the running programs.",
               ["$ vx machine capture   →   common point",
                "Target       original process + project edits",
                "Left fork    Redis with persistence disabled",
                "Right fork   PostgreSQL with an open transaction",
                "Goal         one new machine, all three originals still usable"])
        root.update()
        recorder = subprocess.Popen([
            "ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-f", "x11grab",
            "-draw_mouse", "0", "-video_size", "1440x810", "-framerate", "12",
            "-i", os.environ["DISPLAY"], "-c:v", "libx264", "-preset", "veryfast",
            "-threads", "2", "-crf", "19", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
            str(out / "demo.mp4")], stdin=subprocess.DEVNULL)
    elif line.startswith("Ancestor point:"):
        state["point"] = line.split()[-1]
    elif line.startswith("Live machines:"):
        parts = line.split()
        screen("One ancestor, three live machines",
               "Virtax copies memory and disks. The two branches start different services after the fork.",
               ["Common point   " + state["point"], "Target         " + parts[3],
                "Redis          " + parts[5], "PostgreSQL     " + parts[7],
                "Each branch now has its own project edits."])
    elif line.startswith("PostgreSQL backend="):
        state["pg"] = line
    elif line.startswith("Redis:"):
        state["redis"] = line
    elif line.startswith("after-command: right "):
        screen("One candidate, both services running",
               "The candidate matches the expected files. Its Redis data and live transaction also match.",
               ["Candidate   " + state["candidate"], state["redis_check"], state["pg_check"],
                "Before   " + state["before"], "After    " + state["pg"]])
    elif line.startswith("after-conflict: right "):
        if "pg" not in seen:
            seen.add("pg")
            state["before"] = state["pg"]
            screen("What would a restart lose?",
                   "The Redis data exists only in memory. PostgreSQL has pending writes in a live session.",
                   ["Before the merge", state["redis"], state["before"],
                    "The transaction sees 11 rows. A second connection sees 0."])
    elif line.startswith("CONFLICT "):
        state.setdefault("conflicts", []).append(line)
    elif line == "Conflict plan rejected with exit 2":
        screen("A conflict stops the merge",
               "Every branch is compared with the same ancestor. The disputed project stays untouched.",
               ["$ join.sh plan ... /srv/work/blocked", *state["conflicts"],
                "Exit 2   •   no candidate created"], amber)
    elif line.startswith("Clean plan verified"):
        screen("Compatible edits can proceed",
               "A separate project combines edits from all three machines, including file permissions.",
               ["$ join.sh plan ... /srv/work/clean", 'change "config.ini"   •   delete "obsolete.txt"',
                "Port 9000 + cache 128 + workers 4", "Expected tree checked independently",
                "Next: restore Redis, then deliberately break PostgreSQL recovery."])
    elif line.startswith("PASS: PostgreSQL restore failed"):
        screen("The second restore fails",
               "We withheld PostgreSQL’s checkpoint inventory after Redis was already running.",
               ["$ join.sh merge ... /srv/work/clean", "Redis restored and answered its memory challenge.",
                "PostgreSQL restore rejected the missing inventory.",
                "Disposable candidate discarded. Checking all three originals."], amber)
    elif line == "Retrying with fresh checkpoints":
        screen("The originals survived",
               "Every original passed its process and file checks. We can retry from fresh checkpoints.",
               ["$ join.sh merge ... /srv/work/clean", "Original PIDs and memory proofs matched.",
                "Project bytes and permissions matched.", "Virtax forks the target again.",
                "CRIU restores the donor processes into that new machine."])
    elif line.startswith("Verified candidate "):
        state["candidate"] = line.split()[-1]
    elif line.startswith("command-target/left:"):
        state["redis_check"] = line
    elif line.startswith("command-target/right:"):
        state["pg_check"] = line
    elif line.startswith("Committed "):
        state["commit"] = line
    elif line.startswith("PASS: Redis state"):
        screen("Commit here. Leave the donor open.",
               "A second reader on the merged machine now sees all 11 rows. The donor still sees zero.",
               ["Candidate   " + state["commit"], "Donor       " + state["pg"],
                "All three originals passed the final checks.",
                "Scope   /   managed local services, quiet project files",
                "Evidence   /   full run and tests in the public repository"])


def poll():
    while not events.empty():
        line = events.get()
        if line is None:
            if not recorder or "commit" not in state:
                raise RuntimeError("incomplete evidence")
            root.after(11500, finish)
            return
        show(line)
        if line.startswith(("after-conflict: right ", "after-command: right ", "PASS: PostgreSQL restore failed")):
            root.after(6700, poll)
            return
    root.after(80, poll)


def finish():
    recorder.terminate()
    recorder.wait(timeout=15)
    root.destroy()


def stop_on_error(kind, error, traceback):
    root.quit()
    if recorder and recorder.poll() is None:
        recorder.terminate()
    print(f"Recording failed: {kind.__name__} at line {traceback.tb_lineno}", file=sys.stderr)


root.report_callback_exception = stop_on_error
threading.Thread(target=stream, daemon=True).start()
root.after(80, poll)
root.mainloop()
if not recorder or recorder.poll() is None or "commit" not in state:
    sys.exit("incomplete recording")
