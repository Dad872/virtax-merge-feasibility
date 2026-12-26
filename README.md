# Virtax live project merge

The experiment starts a Debian EFI guest on Virtax 0.1.21 and forks it twice. The target and both donors edit a shared project. Each donor starts a Python process. A disposable target fork receives the merged files and the two restored processes.

## Run

Use **Virtax three-way merge and recovery** in GitHub Actions. The workflow uses a standard Ubuntu 26.04 x86-64 runner with KVM, kernel 6.17 or later and at least 80 GiB free. It changes the fresh runner's network and storage configuration. Use only disposable infrastructure.

The runner generates temporary credentials and retains the checkpoints and file snapshots privately. The downloadable artifact contains the public test log. Both PASS lines and a successful job are required.

## File merge

The runner captures an independent file snapshot of the common ancestor and each branch. For every path, the planner reconciles all changes against that ancestor. Identical edits collapse into one. Compatible text hunks, permission changes, new files, deletions and unilateral binary changes are preserved. Unresolved changes return exit status 2 with a private report containing the alternatives and a review preview. The target is left alone.

The input is a quiescent project tree containing ordinary files and directories. The planner supports up to 4096 entries and 16 MiB per input tree. Text hunks use UTF-8 lines, with a 4000-line limit for concurrent edits. Links and special modes are refused. Ownership, timestamps, xattrs, external process dependencies and arbitrary concurrent writes are outside the supported model. Treat reports as sensitive because they contain file data.

Run the unit tests with python3 -m unittest -v test_filemerge. The live experiment checks two independent fixtures. The clean tree must match a separately specified file oracle. The blocked tree must report exactly the text, binary and delete-versus-edit conflicts, retain the compatible changes in its preview, and remain unchanged on the target.

## Failure test

1. Record process proofs and project snapshots on all originals. Save a target point and checkpoint the donors using CRIU leave-running mode.
2. Apply the clean plan only on a disposable target fork. Restore the first process, withhold the second checkpoint inventory on that copy and require the second restore to fail.
3. Verify all original PIDs, memory responses, counters, file bytes and permissions. Check for foreign sockets.
4. Discard the failed target and retry from a new fork. Check all three processes, both project trees and all originals again.

This tests one controlled restore failure using local Unix sockets. Controller crashes and live external connections require separate experiments.
## Verified run
The [December 26 run](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51935741804) passed seven unit tests and the live Virtax experiment at commit 2951206. All expected file entries and permissions matched. The conflict preview kept the cache size of 128 while reporting incompatible logging levels. All originals passed the checks after conflict refusal, after the injected restore failure and after the successful retry.
