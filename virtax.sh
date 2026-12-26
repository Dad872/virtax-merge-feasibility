#!/usr/bin/env bash
# Source from run.sh after the original guest and the isolated relay are ready.
# Restore processes only in throwaway targets. Donors use temporary /run storage.
capture() {
  local machine_name=$1 snapshot_name=$2 id
  echo "Capture $snapshot_name" >&3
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
    copy=$(vx disk copy "$source" --name "$prefix$name-$disk" --json | jq -er .id)
    timeout 65s vx disk wait "$copy"
    disks[$disk]=$copy
  done
  echo "Starting $name" >&3
  machine[$name]=$(timeout 65s vx machine create "${disks[boot]}" --point "$point" --name "$prefix$name" \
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
  [[ $name == failed-target || $name == join-ancestor || $name == join-candidate ]]
  vx machine stop "${machine[$name]}" --wait
  vx machine remove "${machine[$name]}" --disks all
  echo "Discarded $name" >&3
  unset "machine[$name]" "endpoint[$name]"
}

prefix=${prefix:-}
declare -A pid proof initial last checkpoint_counter
declare -A owner=([original]=base [left]=left [right]=right)
challenge=$(openssl rand -hex 32)

observe() {
  local host=$1 name=$2
  if [[ ${APP_MODE:-} == databases && $name != original ]]; then
    remote "$host" "sudo env DB_TRIAL=${DB_TRIAL:-0} python3 /opt/apps.py ask $name $challenge" 2>"$tmp/app-check"
    if [[ $name == right ]]; then
      grep -E '^PostgreSQL backend=[0-9]+ txid=[0-9]+ session_rows=[0-9]+ independent_rows=0$' "$tmp/app-check" >&3
    else
      grep -E '^Redis: [0-9]+ keys, late_write=[01], persistence disabled$' "$tmp/app-check" >&3
    fi
  else
    remote "$host" "sudo python3 /opt/probe.py $name ask $challenge"
  fi
}

record_process() {
  local name=$1
  read -r "pid[$name]" "proof[$name]" "initial[$name]" < <(
    observe "${owner[$name]}" "$name"
  )
  [[ ${proof[$name]} =~ ^[a-f0-9]{64}$ && ${initial[$name]} =~ ^[0-9]+$ ]]
  last[${owner[$name]}/$name]=${initial[$name]}
}

check_process() {
  local host=$1 name=$2 p h count previous
  read -r p h count < <(observe "$host" "$name")
  [[ $p == "${pid[$name]}" && $h =~ ^[a-f0-9]{64}$ && $count =~ ^[0-9]+$ ]]
  if [[ $h != "${proof[$name]}" ]]; then
    echo "Rejected changed state on $host/$name" >&3
    return 75
  fi
  previous=${last[$host/$name]:-${checkpoint_counter[$name]}}
  (( count > previous ))
  echo "$host/$name: PID and memory proof match, counter $previous -> $count" >&3
  last[$host/$name]=$count
}

export_donor() {
  local name=$1
  echo "Checkpointing $name" >&3
  check_process "$name" "$name"
  checkpoint_counter[$name]=${last[$name/$name]}
  # The workspace is read-only here. Only transient CRIU data goes into /run.
  local injection=none
  if [[ ${APP_MODE:-} == databases && $name == left && ${DB_FAULT:-} == donor-write ]]; then injection=donor-write; fi
  remote "$name" "sudo python3 - ${pid[$name]} $name ${APP_MODE:-probes} $injection" >"$tmp/$name.tar" <<'PY'
import subprocess, sys, tarfile, tempfile
pid, name, profile, injection = sys.argv[1:]
with tempfile.TemporaryDirectory(dir="/run") as checkpoint:
    result = subprocess.run(["criu", "dump", "-t", pid, "-D", checkpoint, "-o", "dump.log",
                             "--leave-running"], stdout=sys.stderr)
    if result.returncode:
        print(open(checkpoint + "/dump.log").read()[-4000:], file=sys.stderr)
        sys.exit(result.returncode)
    if injection == "donor-write":
        redis = ["redis-cli", "--raw", "-s", "/run/redis-join/redis.sock"]
        if subprocess.check_output(redis + ["SET", "during-export", "landed", "NX"]).strip() != b"OK":
            raise RuntimeError("write was not applied")
        if subprocess.check_output(redis + ["GET", "during-export"]).strip() != b"landed":
            raise RuntimeError("write verification failed")
        print("Redis write confirmed after dump and before archive transfer", file=sys.stderr)
    with tarfile.open(mode="w|", fileobj=sys.stdout.buffer) as bundle:
        bundle.add(checkpoint, arcname="run/checkpoint")
        if profile == "databases" and name == "right":
            bundle.add("/srv/pgdata", arcname="srv/pgdata")
            bundle.add("/run/pg-join.pid", arcname="run/pg-join.pid")
PY
  test -s "$tmp/$name.tar"
  check_process "$name" "$name"
  check_donor_files "$name"
  echo "Checkpoint verified for $name" >&3
}
stage_donor() {
  local target=$1 name=$2
  [[ $target == failed-target || $target == retry-target || $target == join-candidate ]]
  [[ $name == left || $name == right ]]
  if [[ ${APP_MODE:-} == databases && $name == right ]]; then
    remote "$target" 'sudo mkdir -m 700 /srv/pg-transfer && sudo tar -C /srv/pg-transfer -xf -' <"$tmp/$name.tar"
    remote "$target" 'sudo mv /srv/pgdata /srv/pg-transfer/initial-data && sudo mv /srv/pg-transfer/srv/pgdata /srv/pgdata && sudo mv /srv/pg-transfer/run/pg-join.pid /run/pg-join.pid'
  else
    remote "$target" "sudo mkdir /run/$name && sudo tar -C /run/$name -xf -" <"$tmp/$name.tar"
  fi
}

restore_donor() {
  local target=$1 name=$2
  [[ $target == failed-target || $target == retry-target || $target == join-candidate ]]
  local checkpoint="/run/$name/run/checkpoint"
  if [[ ${APP_MODE:-} == databases && $name == right ]]; then
    checkpoint=/srv/pg-transfer/run/checkpoint
  fi
  echo "Restoring $name on $target" >&3
  if ! remote "$target" "sudo criu restore -D $checkpoint -o restore.log --restore-detached"; then
    remote "$target" "sudo tail -c 5000 $checkpoint/restore.log" >&2 || true
    return 1
  fi
  echo "Restored $name on $target" >&3
}

connect() {
  local name=$1
  endpoint[$name]=$(vx machine get "${machine[$name]}" --json | jq -er '[.. | objects | select(.name? == "eth0") | .address? | strings | select(test("^[0-9.]+$"))][0]')
  echo "Obtained guest address for $name" >&3
  local attempts=30 i
  if [[ $name != base ]]; then attempts=6; fi
  for ((i=1; i<=attempts; i++)); do
    if remote "$name" true 2>"$tmp/ssh-error"; then return; fi
    sleep 2
  done
  grep -Eio "refused|timed out|permission denied|unreachable|closed|reset|not found|failed|unsupported|invalid|unknown|denied|no route|not connected|no such|not available|not running|unable|not ready|broken pipe|bad|not a|proxy|connection|host key|timeout|not permitted|not allowed|not supported|can.t|could not|command|exit status|authentication|no matching" "$tmp/ssh-error" | sort -u >&3 || true
  return 1
}
remote() {
  local name=$1
  shift
  ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new -o "ProxyCommand=vx machine exec $builder --input -- nc %h %p" "debian@${endpoint[$name]}" "$@"
}
