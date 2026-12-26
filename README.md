# Virtax merge experiment

A live Debian EFI guest on Virtax 0.1.21 becomes the common ancestor of two donor machines. Each donor starts its own Python process and creates a project file. The original target keeps its existing process.

## Run

Use the **Virtax disposable target and recovery** workflow on a standard GitHub-hosted Ubuntu 26.04 x86-64 runner. Select **Run workflow** in Actions. The runner must have working KVM, kernel 6.17 or later and at least 80 GiB free. The setup uses a fresh runner and changes its networking and storage. Run it only on disposable infrastructure.

The workflow creates temporary credentials and stores checkpoints only on the runner. Its artifact contains the public test log. The job must print the final PASS line and exit successfully.

## Failure test

1. Save a target point and checkpoint the donor processes with CRIU in leave-running mode. The temporary checkpoint directory lives under /run and is removed after transfer.
2. Restore the first donor in a disposable target. Withhold the second checkpoint's inventory on that target and require the second restore to fail.
3. Check all originals for the same PID, matching memory challenge response, increasing counter, identical project file hashes and modes, and absence of foreign sockets.
4. Remove the failed target and retry from a fresh fork with the unmodified archives. Verify both restored programs, the target's original program and the three expected files. Repeat the original-machine checks.

The experiment uses disjoint files and local Unix sockets. It covers one controlled failure during restore. General file merging, external connections, concurrent writes and crash recovery remain outside this test.
