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

check_files() {
  local name=$1 expected=$2
  remote "$name" 'cd /srv/work && find . -mindepth 1 -printf "%y %m %P\n" | LC_ALL=C sort && sha256sum -- *' >"$tmp/actual"
  cmp "$tmp/expected-$expected" "$tmp/actual"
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
        bundle.add("/srv/work/" + name, arcname="srv/work/" + name)
PY
  test -s "$tmp/$name.tar"
  check_process "$name" "$name"
  check_files "$name" "$name"
}
stage_donor() {
  local target=$1 name=$2
  [[ $target == failed-target || $target == retry-target ]]
  [[ $name == left || $name == right ]]
  remote "$target" "sudo mkdir /run/$name && sudo tar -C /run/$name -xf - && sudo cp /run/$name/srv/work/$name /srv/work/" <"$tmp/$name.tar"
}

restore_donor() {
  local target=$1 name=$2
  [[ $target == failed-target || $target == retry-target ]]
  remote "$target" "sudo criu restore -D /run/$name/run/checkpoint -o restore.log --restore-detached"
}

stage=branches
ancestor=$(capture base ancestor)
for name in left right; do
  fork_from "$name" "$ancestor"
  remote "$name" "sudo sh -c 'echo $name > /srv/work/$name'"
  start "$name" "$name"
done
for name in original left right; do record_process "$name"; done
stage=distinct-proofs
[[ ${proof[left]} != "${proof[right]}" && ${proof[left]} != "${proof[original]}" && ${proof[right]} != "${proof[original]}" ]]
stage=distinct-pids
[[ ${pid[left]} != "${pid[right]}" && ${pid[left]} != "${pid[original]}" && ${pid[right]} != "${pid[original]}" ]]
stage=baseline
for name in base left right; do
  remote "$name" 'cd /srv/work && find . -mindepth 1 -printf "%y %m %P\n" | LC_ALL=C sort && sha256sum -- *' >"$tmp/expected-$name"
done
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
check_files failed-target base
stage=stage-left
stage_donor failed-target left
stage=restore-left
restore_donor failed-target left
stage=verify-left
check_process failed-target left
echo 'First donor restored on disposable target' >&3
stage=injected-failure
# Keep setup outside the expected failure so a broken transfer cannot pass.
stage_donor failed-target right
remote failed-target 'sudo mv /run/right/run/checkpoint/inventory.img /run/right/inventory.saved'
if restore_donor failed-target right; then
  echo 'Unexpected success with missing inventory' >&3
  exit 1
else
  rc=$?
  [[ $rc == 1 ]]
fi
remote failed-target 'sudo test -s /run/right/run/checkpoint/restore.log && test ! -e /run/merge-right.sock'
check_process failed-target left
echo 'Injected failure: second CRIU restore rejected missing inventory' >&3
stage=verify-originals
check_originals after-failure
discard_fork failed-target

stage=fresh-retry
fork_from retry-target "$target_point"
check_files retry-target base
remote retry-target 'test ! -e /run/merge-left.sock && test ! -e /run/merge-right.sock'
for name in left right; do
  stage="retry-$name"
  stage_donor retry-target "$name"
  restore_donor retry-target "$name"
done
stage=verify-retry
for name in original left right; do check_process retry-target "$name"; done
remote retry-target 'cd /srv/work && test "$(ls -1 | xargs)" = "base left right" && test "$(cat base left right | xargs)" = "common left right"'
check_originals after-retry
echo 'PASS: all three originals survived a failed merge and a fresh retry' >&3
