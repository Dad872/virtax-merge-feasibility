#!/usr/bin/env bash
# Source from run.sh after the original guest and the isolated relay are ready.
# Restore processes only in throwaway targets. Donors use temporary /run storage.
capture() {
  local machine_name=$1 snapshot_name=$2 id
  echo "Capture $snapshot_name, worker disk free $(df -BG --output=avail / | tail -1 | tr -d ' ')" >&3
  id=$(timeout 45s vx machine capture "${machine[$machine_name]}" --name "$snapshot_name" --json | jq -er .id)
  echo "Waiting for $snapshot_name" >&3
  timeout 65s vx point wait "$id" >/dev/null
  echo "Point ready: $snapshot_name" >&3
  printf '%s\n' "$id"
}

fork_from() {
  local name=$1 point=$2 info disk source copy
  local -A disks=()
  info=$(vx point get "$point" --json)
  for disk in boot seed; do
    source=$(jq -er --arg d "$disk" '.disks[] | select(.name==$d) | .disk' <<<"$info")
    copy=$(vx disk copy "$source" --name "$name-$disk" --json | jq -er .id)
    timeout 65s vx disk wait "$copy"
    disks[$disk]=$copy
  done
  echo "Starting $name" >&3
  machine[$name]=$(timeout 65s vx machine create "${disks[boot]}" --point "$point" --name "$name" \
    --block "seed=${disks[seed]}" --net "eth0=$net" --json | jq -er .id)
  if ! timeout 45s vx machine wait "${machine[$name]}" running; then
    vx machine get "${machine[$name]}" --json >"$tmp/state" || true
    python3 - "$tmp/state" <<'PY' >&3
import sys
from pathlib import Path
data=Path(sys.argv[1]).read_text().lower()
print("Worker diagnostic categories:", [x for x in ("starting","stopped","running","waiting","memory","disk","network","vmm","failed","error","pool","room","device","state","layer","point","worker","architecture","incompatible","ready","address","storage","lost","missing","refused") if x in data])
PY
    return 1
  fi
  connect "$name"
}

discard_fork() {
  local name=$1
  [[ $name == failed-target ]]
  vx machine stop "${machine[$name]}" --wait
  vx machine remove "${machine[$name]}" --disks all
  unset "machine[$name]" "endpoint[$name]"
}

declare -A pid proof initial last checkpoint_counter
declare -A owner=([original]=base [left]=left [right]=right)
challenge=$(openssl rand -hex 32)

record_process() {
  local name=$1
  read -r "pid[$name]" "proof[$name]" "initial[$name]" < <(
    remote "${owner[$name]}" "sudo python3 /opt/probe.py $name ask $challenge"
  )
  [[ ${proof[$name]} =~ ^[a-f0-9]{64}$ && ${initial[$name]} =~ ^[0-9]+$ ]]
  last[${owner[$name]}/$name]=${initial[$name]}
}

check_process() {
  local host=$1 name=$2 p h count previous
  read -r p h count < <(remote "$host" "sudo python3 /opt/probe.py $name ask $challenge")
  [[ $p == "${pid[$name]}" && $h == "${proof[$name]}" && $count =~ ^[0-9]+$ ]]
  previous=${last[$host/$name]:-${checkpoint_counter[$name]}}
  (( count > previous ))
  echo "$host/$name: PID and memory proof match, counter $previous -> $count" >&3
  last[$host/$name]=$count
}

read_tree() {
  remote "$1" "sudo python3 /opt/filemerge.py snapshot /srv/work/$2"
}

check_files() {
  local name=$1 expected=$2 case
  for case in clean blocked; do
    read_tree "$name" "$case" >"$tmp/actual"
    cmp "$tmp/$expected-$case" "$tmp/actual"
  done
}

check_merged_files() {
  read_tree "$1" clean >"$tmp/actual"
  cmp "$tmp/expected-clean" "$tmp/actual"
}

check_candidate() {
  check_merged_files "$1"
  read_tree "$1" blocked >"$tmp/actual"
  cmp "$tmp/base-blocked" "$tmp/actual"
  echo "$1: exact merged files and permissions, rejected tree untouched" >&3
}

check_lost_edit() {
  local target=$1 rc=0
  [[ $target == failed-target ]]
  check_candidate "$target"
  remote "$target" "sudo python3 /opt/trials.py mutate $TRIAL /srv/work/clean"
  # Use the same live read and exact comparison as the positive check.
  check_merged_files "$target" || rc=$?
  [[ $rc == 1 ]]
  PYTHONPATH="$root" python3 - "$tmp/expected-clean" "$tmp/actual" <<'PY'
import json, os, sys
from trials import get_trial
t = get_trial(int(os.environ["TRIAL"]))
expected, actual = [json.load(open(p)) for p in sys.argv[1:]]
if expected[t.path]["data"] != t.expected.hex():
    raise ValueError("wrong oracle")
expected[t.path]["data"] = t.lost.hex()
if actual != expected:
    raise ValueError("unexpected mutation")
PY
  echo "PASS: trial $TRIAL caught the lost edit" >&3
}

prepare_plans() {
  local case name role rc
  for case in clean blocked; do
    for name in base left right; do
      role=$name
      if [[ $name == base ]]; then role=target; fi
      read_tree "$name" "$case" >"$tmp/$name-$case"
      python3 "$root/cases.py" expected "$role" "$case" >"$tmp/oracle"
      cmp "$tmp/oracle" "$tmp/$name-$case"
    done
    python3 "$root/cases.py" expected expected "$case" >"$tmp/expected-$case"
    rc=0
    python3 "$root/filemerge.py" plan "$tmp/ancestor-$case" "$tmp/base-$case" \
      "$tmp/left-$case" "$tmp/right-$case" "$tmp/plan-$case" >"$tmp/conflicts-$case" || rc=$?
    if [[ $case == clean ]]; then
      [[ $rc == 0 ]]
    else
      [[ $rc == 2 ]]
    fi
    python3 "$root/cases.py" verify "$case" "$tmp/plan-$case" >&3
    # Only the fixed, independently verified fixture names are public.
    if [[ $case == blocked ]]; then
      grep -E '^CONFLICT "(config.ini|logo.bin|obsolete.txt)" (overlapping-text|binary-content|delete-modify)$' "$tmp/conflicts-$case" >&3
    fi
  done
}

apply_files() {
  local target=$1
  [[ $target == failed-target || $target == retry-target ]]
  check_files "$target" base
  remote "$target" 'sudo python3 /opt/filemerge.py apply /srv/work/clean' <"$tmp/plan-clean"
  check_candidate "$target"
}

check_originals() {
  local phase=$1 host name
  for name in original left right; do
    host=${owner[$name]}
    check_process "$host" "$name"
    check_files "$host" "$host"
    for other in left right; do
      if [[ $host != "$other" ]]; then
        remote "$host" "test ! -e /run/merge-$other.sock"
      fi
    done
    echo "$phase: $host project tree unchanged and no foreign sockets" >&3
  done
}

export_donor() {
  local name=$1
  check_process "$name" "$name"
  checkpoint_counter[$name]=${last[$name/$name]}
  # The workspace is read-only here. Only transient CRIU data goes into /run.
  remote "$name" "sudo python3 - ${pid[$name]} $name" >"$tmp/$name.tar" <<'PY'
import subprocess, sys, tarfile, tempfile
pid, name = sys.argv[1:]
with tempfile.TemporaryDirectory(dir="/run") as checkpoint:
    subprocess.run(["criu", "dump", "-t", pid, "-D", checkpoint, "-o", "dump.log",
                    "--leave-running"], check=True, stdout=sys.stderr)
    with tarfile.open(mode="w|", fileobj=sys.stdout.buffer) as bundle:
        bundle.add(checkpoint, arcname="run/checkpoint")
PY
  test -s "$tmp/$name.tar"
  check_process "$name" "$name"
  check_files "$name" "$name"
}
stage_donor() {
  local target=$1 name=$2
  [[ $target == failed-target || $target == retry-target ]]
  [[ $name == left || $name == right ]]
  remote "$target" "sudo mkdir /run/$name && sudo tar -C /run/$name -xf -" <"$tmp/$name.tar"
}

restore_donor() {
  local target=$1 name=$2
  [[ $target == failed-target || $target == retry-target ]]
  remote "$target" "sudo criu restore -D /run/$name/run/checkpoint -o restore.log --restore-detached"
}

stage=branches
for case in clean blocked; do
  read_tree base "$case" >"$tmp/ancestor-$case"
  python3 "$root/cases.py" expected ancestor "$case" >"$tmp/oracle"
  cmp "$tmp/oracle" "$tmp/ancestor-$case"
done
ancestor=$(capture base ancestor)
remote base "sudo env TRIAL=$TRIAL python3 /opt/cases.py populate target /srv/work"
for name in left right; do
  fork_from "$name" "$ancestor"
  remote "$name" "sudo env TRIAL=$TRIAL python3 /opt/cases.py populate $name /srv/work"
  start "$name" "$name"
done
for name in original left right; do record_process "$name"; done
stage=distinct-proofs
[[ ${proof[left]} != "${proof[right]}" && ${proof[left]} != "${proof[original]}" && ${proof[right]} != "${proof[original]}" ]]
stage=distinct-pids
[[ ${pid[left]} != "${pid[right]}" && ${pid[left]} != "${pid[original]}" && ${pid[right]} != "${pid[original]}" ]]
stage=plan
prepare_plans
stage=baseline
check_originals after-conflict
check_originals before
stage=target-point
checkpoint_counter[original]=${last[base/original]}
target_point=$(capture base target-before-merge)
for name in left right; do
  stage="export-$name"
  export_donor "$name"
done

stage=failed-candidate
fork_from failed-target "$target_point"
stage=candidate-baseline
apply_files failed-target
first=left
second=right
if (( TRIAL % 2 == 0 )); then first=right; second=left; fi
stage=stage-first
stage_donor failed-target "$first"
stage=restore-first
restore_donor failed-target "$first"
stage=verify-first
check_process failed-target "$first"
echo 'First donor restored on disposable target' >&3
stage=injected-failure
# Keep setup outside the expected failure so a broken transfer cannot pass.
stage_donor failed-target "$second"
fault=$(python3 "$root/trials.py" fault "$TRIAL")
if [[ $fault == stale ]]; then
  # Applying the original plan twice must fail on the changed target.
  rc=0
  remote failed-target 'sudo python3 /opt/filemerge.py apply /srv/work/clean' <"$tmp/plan-clean" 2>"$tmp/rejection" || rc=$?
  [[ $rc == 1 ]]
  grep -Fq 'target drifted from merge input' "$tmp/rejection"
  echo 'Injected failure: stale file plan rejected' >&3
else
  image=inventory.img
  if [[ $fault == core ]]; then image="core-${pid[$second]}.img"; fi
  remote failed-target "sudo mv /run/$second/run/checkpoint/$image /run/$second/withheld"
  rc=0
  restore_donor failed-target "$second" || rc=$?
  [[ $rc == 1 ]]
  remote failed-target "sudo test -s /run/$second/run/checkpoint/restore.log"
  echo "Injected failure: second CRIU restore rejected missing $fault" >&3
fi
remote failed-target "test ! -e /run/merge-$second.sock"
check_process failed-target "$first"
stage=verify-originals
check_originals after-failure
stage=lost-edit
check_lost_edit failed-target
check_originals after-mutation
discard_fork failed-target

stage=fresh-retry
fork_from retry-target "$target_point"
apply_files retry-target
remote retry-target 'test ! -e /run/merge-left.sock && test ! -e /run/merge-right.sock'
for name in "$first" "$second"; do
  stage="retry-$name"
  stage_donor retry-target "$name"
  restore_donor retry-target "$name"
done
stage=verify-retry
for name in original left right; do check_process retry-target "$name"; done
check_candidate retry-target
check_originals after-retry
echo 'PASS: three-way merge and conflict refusal matched independent file oracles' >&3
echo 'PASS: all three originals survived a failed merge and a fresh retry' >&3
