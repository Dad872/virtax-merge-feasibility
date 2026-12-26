#!/usr/bin/env bash
# Join a prepared target and two managed donors on a trusted Virtax network.
set -euo pipefail
umask 077
usage() {
  echo 'Usage: bash join.sh plan|merge POINT TARGET LEFT RIGHT NETWORK RELAY PROJECT'
  echo 'PROJECT is an absolute guest path under /srv/work. The common point must predate the edits.'
  echo 'The guests must have /opt/filemerge.py, /opt/probe.py, CRIU and SSH configured.'
  echo 'Use APP_MODE=databases for a prepared Redis left and PostgreSQL right branch.'
}
if [[ ${1:-} == --help ]]; then usage; exit 0; fi
if [[ $# != 8 || ( $1 != plan && $1 != merge ) ]]; then usage >&2; exit 64; fi
action=$1
ancestor=$2
net=$6
builder=$7
project=$8
[[ $project =~ ^/srv/work(/[a-zA-Z0-9_-]+)*$ ]] || exit 64
for id in "$ancestor" "$3" "$4" "$5" "$net" "$builder"; do
  [[ $id =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || exit 64
done
[[ $3 != "$4" && $3 != "$5" && $4 != "$5" ]] || exit 64
root=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
exec 3>&2
declare -A machine=([base]="$3" [left]="$4" [right]="$5") endpoint
prefix="j$(openssl rand -hex 4)-"
source "$root/virtax.sh"
keep=0
cleanup() {
  local result=$? name
  trap - EXIT
  set +e
  for name in join-ancestor join-candidate; do
    if [[ $name == join-candidate && $keep == 1 ]]; then continue; fi
    if [[ -n ${machine[$name]:-} ]]; then
      if ! discard_fork "$name" >&2; then
        echo "Cleanup required for $name" >&2
        result=1
      fi
    fi
  done
  [[ ! -d $tmp ]] || python3 -c 'import os,shutil,sys; p=sys.argv[1]; assert os.path.basename(p).startswith("tmp."); shutil.rmtree(p)' "$tmp"
  exit "$result"
}
trap cleanup EXIT
read_project() {
  remote "$1" "sudo python3 /opt/filemerge.py snapshot $project"
}
check_donor_files() {
  read_project "$1" >"$tmp/current"
  cmp -s "$tmp/$1" "$tmp/current" || { echo "Project changed on $1" >&2; return 1; }
}
for name in base left right; do
  connect "$name"
  read_project "$name" >"$tmp/$name"
done
fork_from join-ancestor "$ancestor"
read_project join-ancestor >"$tmp/ancestor"
discard_fork join-ancestor
python3 "$root/filemerge.py" plan "$tmp/ancestor" "$tmp/base" "$tmp/left" "$tmp/right" "$tmp/plan" >&2
python3 - "$tmp/plan" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
for path in sorted(report["tree"].keys() | report["target"].keys()):
    before, after = report["target"].get(path), report["tree"].get(path)
    if before != after:
        print("add" if before is None else "delete" if after is None else "change", json.dumps(path))
PY
if [[ $action == plan ]]; then exit 0; fi
for name in original left right; do record_process "$name"; done
[[ ${pid[left]} != "${pid[right]}" && ${pid[left]} != "${pid[original]}" && ${pid[right]} != "${pid[original]}" ]]
[[ ${proof[left]} != "${proof[right]}" && ${proof[left]} != "${proof[original]}" && ${proof[right]} != "${proof[original]}" ]]
checkpoint_counter[original]=${last[base/original]}
point=$(capture base "${prefix}target")
for name in left right; do export_donor "$name"; done
fork_from join-candidate "$point"
remote join-candidate "sudo python3 /opt/filemerge.py apply $project" <"$tmp/plan"
for name in left right; do
  stage_donor join-candidate "$name"
  if [[ ${APP_MODE:-} == databases && ${DB_FAULT:-} == restore && $name == right ]]; then
    check_process join-candidate left
    remote join-candidate 'sudo mv /srv/pg-transfer/run/checkpoint/inventory.img /srv/pg-transfer/withheld'
    rc=0
    restore_donor join-candidate right || rc=$?
    [[ $rc == 1 ]]
    remote join-candidate 'sudo test -s /srv/pg-transfer/run/checkpoint/restore.log && test ! -S /run/pg-join/control.sock'
    check_process join-candidate left
    echo 'PostgreSQL restore rejected missing inventory after Redis restored' >&3
    exit 76
  fi
  restore_donor join-candidate "$name"
done
for name in original left right; do
  check_process join-candidate "$name"
  check_process "${owner[$name]}" "$name"
  check_donor_files "${owner[$name]}"
done
read_project join-candidate >"$tmp/result"
python3 - "$tmp/plan" "$tmp/result" <<'PY'
import json, sys
expected, actual = [json.load(open(path)) for path in sys.argv[1:]]
if expected["tree"] != actual:
    raise SystemExit("candidate verification failed")
PY
keep=1
echo "Verified candidate ${machine[join-candidate]}"
