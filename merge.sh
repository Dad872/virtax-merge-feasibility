#!/usr/bin/env bash
check_donor_files() { check_files "$1" "$1"; }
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

stage=branches
for case in clean blocked; do
  read_tree base "$case" >"$tmp/ancestor-$case"
  python3 "$root/cases.py" expected ancestor "$case" >"$tmp/oracle"
  cmp "$tmp/oracle" "$tmp/ancestor-$case"
done
ancestor=$(capture base ancestor)
echo "Ancestor point: $ancestor" >&3
remote base "sudo env TRIAL=$TRIAL python3 /opt/cases.py populate target /srv/work"
for name in left right; do
  fork_from "$name" "$ancestor"
  remote "$name" "sudo env TRIAL=$TRIAL python3 /opt/cases.py populate $name /srv/work"
  start "$name" "$name"
done
echo "Live machines: target ${machine[base]} left ${machine[left]} right ${machine[right]}" >&3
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
if [[ ${CLI_ONLY:-0} == 1 ]]; then
  stage=command-conflict
  args=("$ancestor" "${machine[base]}" "${machine[left]}" "${machine[right]}" "$net" "$builder")
  rc=0
  bash "$root/join.sh" plan "${args[@]}" /srv/work/blocked >"$tmp/cli-out" 2>"$tmp/cli-error" || rc=$?
  [[ $rc == 2 ]]
  grep '^CONFLICT ' "$tmp/cli-error" >"$tmp/cli-conflicts"
  cmp "$tmp/conflicts-blocked" "$tmp/cli-conflicts"
  echo 'Conflict plan rejected with exit 2' >&3
  check_originals after-command-refusal
  stage=command-plan
  bash "$root/join.sh" plan "${args[@]}" /srv/work/clean >"$tmp/cli-plan"
  grep -Fxq 'change "config.ini"' "$tmp/cli-plan"
  grep -Fxq 'delete "obsolete.txt"' "$tmp/cli-plan"
  echo 'Clean plan verified: change config.ini, delete obsolete.txt' >&3
  check_originals after-plan
  if [[ ${APP_MODE:-} == databases && ${DB_TRIAL:-0} -ge 2 ]]; then
    stage=database-fault
    fault=restore
    expected=76
    if [[ $DB_TRIAL == 3 ]]; then fault=donor-write; expected=75; fi
    rc=0
    DB_FAULT="$fault" bash "$root/join.sh" merge "${args[@]}" /srv/work/clean >"$tmp/rejected" 2>"$tmp/fault-log" || rc=$?
    [[ $rc == "$expected" ]]
    ! grep -q '^Verified candidate ' "$tmp/rejected"
    ! grep -q 'Cleanup required' "$tmp/fault-log"
    if [[ $fault == restore ]]; then
      grep -Fxq 'Restored left on join-candidate' "$tmp/fault-log"
      grep -Fxq 'PostgreSQL restore rejected missing inventory after Redis restored' "$tmp/fault-log"
      grep -Fxq 'Discarded join-candidate' "$tmp/fault-log"
      echo 'PASS: PostgreSQL restore failed after Redis restored, candidate discarded' >&3
    else
      grep -Fxq 'Redis write confirmed after dump and before archive transfer' "$tmp/fault-log"
      grep -Fxq 'Rejected changed state on left/left' "$tmp/fault-log"
      ! grep -q '^Starting join-candidate' "$tmp/fault-log"
      remote left 'sudo redis-cli --raw -s /run/redis-join/redis.sock GET during-export' | grep -Fxq landed
      old_proof=${proof[left]}
      old_pid=${pid[left]}
      record_process left
      [[ ${pid[left]} == "$old_pid" && ${proof[left]} != "$old_proof" ]]
      echo 'PASS: donor write landed during export, stale merge rejected before candidate creation' >&3
    fi
    check_originals after-rejection
    echo 'Retrying with fresh checkpoints' >&3
  fi
  stage=command-merge
  for name in original left right; do
    checkpoint_counter[$name]=${last[${owner[$name]}/$name]}
  done
  if ! bash "$root/join.sh" merge "${args[@]}" /srv/work/clean >"$tmp/cli-result" 2>"$tmp/cli-diagnostics"; then
    python3 "$root/diagnose.py" "$tmp/cli-diagnostics" >&3
    exit 1
  fi
  machine[command-target]=$(awk '/^Verified candidate / {print $3}' "$tmp/cli-result")
  [[ ${machine[command-target]} =~ ^mch_[a-zA-Z0-9]+$ ]]
  echo "Verified candidate ${machine[command-target]}" >&3
  connect command-target
  check_candidate command-target
  for name in original left right; do check_process command-target "$name"; done
  check_originals after-command
  if [[ ${APP_MODE:-} == databases ]]; then
    stage=commit-on-candidate
    if [[ ${DB_TRIAL:-0} == 3 ]]; then
      remote command-target 'sudo redis-cli --raw -s /run/redis-join/redis.sock GET during-export' | grep -Fxq landed
      echo 'PASS: retry included the new Redis key' >&3
    fi
    remote command-target "sudo env DB_TRIAL=${DB_TRIAL:-0} python3 /opt/apps.py commit" >&3
    check_originals after-commit
    echo 'PASS: Redis state and PostgreSQL open transaction survived the merge' >&3
  fi
  echo 'PASS: command rejected the conflict, planned and verified a live merge' >&3
  exit 0
fi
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
