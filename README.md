# Virtax Live Merge

**Two branches start different services. One new machine gets both services, their live state and the compatible project edits.** The source machines stay available for verification and retry.

[Watch the live demonstration](https://raw.githubusercontent.com/Dad872/virtax-merge-feasibility/main/evidence/demo.mp4) · [Inspect the recording run](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/52018325341) · [Reproduce the database trials](.github/workflows/databases.yml)

A developer starts Redis on one fork and another opens a PostgreSQL transaction on a second. Copying their project files would lose the Redis data and the uncommitted transaction. The merged machine can commit that transaction while a separate reader on the PostgreSQL donor still sees zero rows.

## What we built during the hackathon

The new work in this repository includes the [merge controller](join.sh), [file planner](filemerge.py), [Virtax orchestration](virtax.sh), [database workloads](apps.py), and automated [failure and recovery checks](merge.sh). The earlier QEMU experiment informed the design. Virtax provides the live machine points and independent disk copies. CRIU checkpoints the managed Linux process trees and restores them in the candidate.

The controller uses the common point to establish the original file contents. It rejects conflicts before applying changes. It then forks the target's current point, stages the merged project and restores both donor workloads. Only a verified candidate is returned. A failed restore leaves the originals available for a fresh attempt.

The [recording workflow](.github/workflows/demo.yml) runs trial 2 on a fresh cluster. The [recorder](demo.py) turns the live test output into a sequence of screens. It starts after the guest passes the CRIU check. The linked Actions run contains the underlying checks. The 97-second recording shows PostgreSQL backend 200010 and transaction 725 before and after restore.

```mermaid
flowchart LR
    P[Common Virtax point] --> T[Target]
    P --> L[Redis donor]
    P --> R[PostgreSQL donor]
    T --> C[Disposable target fork]
    L -->|CRIU checkpoint| C
    R -->|CRIU checkpoint and data directory| C
    P --> F[Three-way file plan]
    T --> F
    L --> F
    R --> F
    F -->|Compatible changes| C
    C --> V{Verify}
    V -->|Pass| M[Return candidate ID]
    V -->|Failure| D[Discard candidate]
```

## Reproduce the demonstration

1. On a public GitHub repository with Actions enabled, open **Actions**, choose **Three database trials on Virtax**, then select **Run workflow**. The workflow starts three fresh single-node clusters using standard GitHub-hosted Ubuntu 26.04 runners. Each needs KVM, kernel 6.17 or later and 80 GiB free on the runner. It installs Virtax 0.1.21, boots a Debian EFI guest and configures the private network. No Boxd account or personal access token is required.
2. Follow the job logs. Trial 2 restores Redis and deliberately withholds the PostgreSQL checkpoint inventory. The failed candidate is discarded. The retry must preserve the process identities and memory proofs, match the expected project tree and commit the pending rows.
3. Check the final donor read. The candidate's separate PostgreSQL reader sees 11 committed rows. The donor's separate reader sees zero. The retained donor session still sees all 11.

For file-only tests, run `python3 -m unittest -v test_filemerge` on Linux. To repeat the ten isolation trials, run **Virtax ten-trial isolation suite**. The separate **Virtax merge command** workflow exercises the managed Python probes.

## Merge existing branches

Use a trusted, isolated Virtax 0.1.21 cluster from a Linux control host with Bash, Python 3.11+, jq, OpenSSH, OpenSSL and an authenticated vx CLI. The command expects the Debian EFI layout used by run.sh. Use the same private network, an OCI relay with nc, and SSH access as debian with noninteractive sudo. Each guest needs /opt/filemerge.py and /opt/probe.py, CRIU, and DHCP on replacement Ethernet adapters. The common point must predate the branch edits, with boot and seed disks and the eth0 device. Supply distinct machine IDs and a project under /srv/work. The project must be quiescent.

    bash join.sh plan "$POINT" "$TARGET" "$LEFT" "$RIGHT" "$NETWORK" "$RELAY" /srv/work/clean
    bash join.sh merge "$POINT" "$TARGET" "$LEFT" "$RIGHT" "$NETWORK" "$RELAY" /srv/work/clean

Plan reads a temporary fork of the common point, reports changes and exits 2 on conflicts. Merge repeats the checks, captures the target and restores the two managed donor probes into a new candidate. The default profile expects the original probe on the target and one named probe on each donor. The database profile replaces the two donor probes with managed services. The command prints the verified candidate ID. The original machines stay running. The operator owns the returned candidate and any retained target point.

The command supports the managed workloads described here. The operator supplies the correct ancestor. Arbitrary processes, external connections and concurrent writes are outside the supported scope. Keep the controller and archives private. The separate Virtax merge command workflow exercises the CLI on fresh machines.

[Command verification on real Virtax](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51938583917) at commit 56a1cc9 covered conflict rejection, a clean plan, a successful join and independent checks of all originals and the candidate.

## Redis and PostgreSQL

The **Three database trials on Virtax** workflow provisions the Debian EFI guests and exercises the database profile. The target runs the original probe. The left donor runs Redis with persistence and TCP disabled. The right donor runs PostgreSQL 15 with an open local client transaction inside its own IPC namespace. Both servers start after the fork. This is for trusted, controlled lab workloads.

    APP_MODE=databases bash join.sh merge "$POINT" "$TARGET" "$LEFT" "$RIGHT" "$NETWORK" "$RELAY" /srv/work/clean

The profile requires the database setup in run.sh and apps.py on the guests. The controller captures Redis and the PostgreSQL process tree with CRIU in leave-running mode. It transfers the PostgreSQL data directory with the checkpoint and restores it only on the disposable candidate. The fixture holds the database quiet during export. Do not use it with concurrent writes, production data or external clients. This is a transfer of separate services. It does not reconcile divergent writes to one database.

[Verified run](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51940687859) at commit 90f9ad7 checked Redis PID, run ID, a memory-only value, ordered list and advancing counter. PostgreSQL answered from backend 200011 with transaction 725 before and after the merge. Its open session saw seven rows while another session saw zero. After committing on the candidate, a separate candidate connection saw seven rows. The donor transaction remained open with zero rows visible to an independent reader. The original machines passed their file and process checks. The run used one free standard GitHub runner.

### Three fresh database trials

[Run 51965089871](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51965089871) at commit 6f259ac ran three independent Virtax clusters on standard GitHub-hosted runners. Set DB_TRIAL to 1, 2 or 3 consistently during fixture setup and merge. Each trial uses a different Redis key and transaction size. Redis verification reads the server command count without incrementing application counters. It checks the run ID, known values, ordered list and key set for the controlled workload.

| Trial | PostgreSQL rows | Failure and result |
|---|---:|---|
| [1](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51965089871/job/160666884026) | 5 | Clean transfer and isolated commit |
| [2](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51965089871/job/160666883973) | 11 | Missing PostgreSQL checkpoint inventory after Redis restoration. Failed candidate discarded, fresh retry passed. |
| [3](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51965089871/job/160666883621) | 13 | New Redis key written after the dump and before archive transfer. Changed donor state rejected before candidate creation. Fresh retry included the new key. |

The test harness uses DB_FAULT only to inject failures. In all three jobs the PostgreSQL backend and transaction IDs survived the merge. A separate candidate connection saw all rows after commit and a separate donor connection still saw zero. All three original machines passed their checks. The write test demonstrates detection of one persistent key change in the checked window. It cannot guarantee detection of transient or later writes.

## Run the file and isolation trials

Use **Virtax ten-trial isolation suite** in GitHub Actions. The workflow uses a standard Ubuntu 26.04 x86-64 runner with KVM, kernel 6.17 or later and at least 80 GiB free. It changes the fresh runner's network and storage configuration. Use only disposable infrastructure.

The runner generates temporary credentials and keeps checkpoints and file snapshots private during the job. The downloadable artifact contains the public test log. The two merge and recovery PASS lines, a lost-edit PASS line, and a successful job are required in every trial.

## File merge

The runner captures an independent file snapshot of the common ancestor and each branch. For every path, the planner reconciles all changes against that ancestor. Identical edits collapse into one. Compatible text hunks, permission changes, new files, deletions and unilateral binary changes are preserved. Unresolved changes return exit status 2 with a private report containing the alternatives and a review preview. The target is left alone.

The input is a quiescent project tree containing ordinary files and directories. The planner supports up to 4096 entries and 16 MiB per input tree. Text hunks use UTF-8 lines, with a 4000-line limit for concurrent edits. Links and special modes are refused. Ownership, timestamps, xattrs, external process dependencies and arbitrary concurrent writes are outside the supported model. Treat reports as sensitive because they contain file data.

Run the unit tests with python3 -m unittest -v test_filemerge. The live experiment checks two independent fixtures. The clean tree must match a separately specified file oracle. The blocked tree must report exactly the text, binary and delete-versus-edit conflicts, retain the compatible changes in its preview, and remain unchanged on the target.

## Failure test

1. Record process proofs and project snapshots on all originals. Save a target point and checkpoint the donors using CRIU leave-running mode.
2. Apply the clean plan only on a disposable target fork. Restore the first process, withhold the second checkpoint inventory on that copy and require the second restore to fail.
3. Verify all original PIDs, memory responses, counters, file bytes and permissions. Check for foreign sockets.
4. Discard the failed target and retry from a new fork. Check all three processes, both project trees and all originals again.

This tests controlled failures using local Unix sockets. Controller crashes and live external connections require separate experiments.

### Earlier file verification
The [December 26 run](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51935741804) passed seven unit tests and the live Virtax experiment at commit 2951206. All expected file entries and permissions matched. The conflict preview kept the cache size of 128 while reporting incompatible logging levels. All originals passed the checks after conflict refusal, after the injected restore failure and after the successful retry.

## Ten fresh trials

Each job provisions a fresh cluster, starts three original machines and uses two disposable targets. The independently specified files in trials.py cover adjacent edits, insertions, deletions, duplicate changes, UTF-8, CRLF, nested paths, binary content, empty files and multiple hunks. The original checks run after conflict refusal, after the injected failure, after a deliberate lost edit, and after retry.

The negative control omits one compatible change from the failed candidate and requires the same exact file comparison as the positive test to reject it. The harness then checks that the omitted change is the only difference from the expected tree. It discards that candidate and restores the unmodified archives on a fresh target.

### Verified results

[Run 51936480012](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012) on commit e43e3f7 passed all ten jobs. Each job used a fresh Ubuntu 26.04 runner, KVM, Virtax 0.1.21 and a Debian EFI guest. Each matched both independent file oracles, reported three conflicts, detected one intentionally lost compatible edit, and completed a clean retry. The three originals passed at four stages per trial (120 post-event checks).

| Trial | Edit history | Injected failure | Result |
|---|---|---|---|
| [1](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577087920) | three-lines | second CRIU restore rejected missing inventory | Pass |
| [2](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577087927) | prepend-and-append | second CRIU restore rejected missing core | Pass |
| [3](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577087937) | delete-and-edit | stale file plan rejected | Pass |
| [4](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577088058) | identical-insert | second CRIU restore rejected missing inventory | Pass |
| [5](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577087871) | utf8-no-final-newline | second CRIU restore rejected missing core | Pass |
| [6](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577087828) | crlf | stale file plan rejected | Pass |
| [7](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577087903) | nested-path | second CRIU restore rejected missing inventory | Pass |
| [8](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577087854) | binary-change | second CRIU restore rejected missing core | Pass |
| [9](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577087993) | empty-file | stale file plan rejected | Pass |
| [10](https://github.com/Dad872/virtax-merge-feasibility/actions/runs/51936480012/job/160577087900) | multi-hunk | second CRIU restore rejected missing inventory | Pass |
