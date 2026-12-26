#!/usr/bin/env bash
set -euo pipefail
umask 077
exec 3>&1
exec >"$RUNNER_TEMP/private-run.log" 2>&1
stage=host
trap 'rc=$?; echo "Failed at $stage, line $LINENO" >&3; exit "$rc"' ERR
export VIRTAX_VERSION=0.1.21
root=$PWD
tmp=$(mktemp -d)
cd "$tmp"
echo "Source $GITHUB_SHA" >&3
uname -rm >&3
free -h >&3
df -h / >&3
test "$(uname -m)" = x86_64
test "$(printf '%s\n' 6.17 "$(uname -r)" | sort -V | head -1)" = 6.17
sudo python3 - <<'PY'
import fcntl, os
with open('/dev/kvm', 'rb+') as kvm:
    assert fcntl.ioctl(kvm, 0xae00, 0) == 12
    os.close(fcntl.ioctl(kvm, 0xae01, 0))
print('KVM_CREATE_VM passed')
PY
echo 'KVM_CREATE_VM passed' >&3
free_gib=$(df -BG --output=avail / | tail -1 | tr -dc 0-9)
if (( free_gib < 86 )); then
  echo "Insufficient space for 64 GiB pool and worker reserve: $free_gib GiB" >&3
  exit 1
fi
stage=host-packages
sudo apt-get update -qq
sudo apt-get install -y -qq genisoimage
sudo systemctl start ssh
mkdir -p -m 700 ~/.ssh
ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519
cat ~/.ssh/id_ed25519.pub >> ~/.ssh/authorized_keys
chmod 600 ~/.ssh/authorized_keys
read -r card address < <(ip route get 1.1.1.1 | sed -nE 's/.* dev ([^ ]+) .*src ([^ ]+).*/\1 \2/p')
ssh-keyscan "$address" >> ~/.ssh/known_hosts 2>/dev/null
curl -fsSL --retry 3 -o virtax-install "https://storage.googleapis.com/virtax-releases/releases/$VIRTAX_VERSION/virtax-install-linux-x86_64"
echo 'dbb0571fd39cd406c2f942604082dab9ca03817319a75e8f544c7a84ae52b7fb  virtax-install' | sha256sum -c
chmod +x virtax-install
./virtax-install init --example single-node
sed -i -E "s/ubuntu@192\.0\.2\.10/$USER@$address/; s/192\.0\.2\.10/$address/g; s/^outside = .*/outside = \"$card\"/; s/^version = .*/version = \"$VIRTAX_VERSION\"/; s/^size = .*/size = \"64GiB\"/" cluster.toml
stage=install
./virtax-install up cluster.toml
export VIRTAX_API="$address"
VIRTAX_API_KEY=$(cat .virtax-state/api-key)
export VIRTAX_API_KEY
echo "::add-mask::$VIRTAX_API_KEY" >&3
curl -fsSL https://storage.googleapis.com/virtax-releases/install-vx.sh | sh
export PATH="$HOME/.local/bin:$PATH"
vx cluster version >&3
stage=disks
vx cluster pool
net=$(vx network create --name lab --json | jq -er .id)
range=$(vx range list --json | jq -er '[.ranges[] | select(.use=="ports")][0].name')
mkdir seed
printf 'instance-id: merge-lab\nlocal-hostname: merge-lab\n' >meta-data
printf '#cloud-config\nssh_authorized_keys:\n  - %s\n' "$(cat ~/.ssh/id_ed25519.pub)" >user-data
genisoimage -quiet -output seed/seed.iso -volid cidata -joliet -rock user-data meta-data
python3 - "$address" >http.log 2>&1 <<'PY' &
from http.server import BaseHTTPRequestHandler, HTTPServer
import re, sys
from pathlib import Path
data = Path("seed/seed.iso").read_bytes()
class Seed(BaseHTTPRequestHandler):
    def do_HEAD(self):
        self.serve(False)
    def do_GET(self):
        self.serve(True)
    def serve(self, body):
        if self.path != "/seed.iso":
            return self.send_error(404)
        start, end = 0, len(data)-1
        if "Range" in self.headers:
            match = re.fullmatch(r"bytes=(\d+)-(\d*)", self.headers["Range"])
            if not match:
                return self.send_error(416)
            start = int(match[1])
            if match[2]:
                end = min(end, int(match[2]))
            if start > end:
                return self.send_error(416)
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
        else:
            self.send_response(200)
        self.send_header("Content-Length", str(end-start+1))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type", "application/octet-stream")
        self.end_headers()
        if body:
            self.wfile.write(data[start:end+1])
HTTPServer((sys.argv[1], 8080), Seed).serve_forever()
PY
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
stage=seed-url
curl -fsS --retry 3 -o /dev/null "http://$address:8080/seed.iso"
boot=$(vx disk from-url https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.raw --name boot --json | jq -er .id)
seed=$(vx disk from-url "http://$address:8080/seed.iso" --name seed --json | jq -er .id)
stage=seed
if ! vx disk wait "$seed" >seed-result 2>&1; then
  echo "Seed import failed" >&3
  vx disk get "$seed" --json >seed-state 2>&1 || true
  python3 - <<'PY' >&3
import re
from pathlib import Path
for name in ("seed-result", "seed-state"):
    s = Path(name).read_text()
    keywords = ("could not", "failed", "not ready", "not found", "public", "private",
                "address", "block", "range", "http", "url", "scheme", "https", "refused",
                "forbidden", "proxy", "connect", "timeout", "download", "status", "length",
                "size", "bytes", "sector", "multiple", "file", "content", "network",
                "worker", "disk", "waiting", "pool", "enough", "space", "valid", "invalid",
                "not", "allowed", "error", "unsupported", "rejected", "redirect", "denied",
                "missing", "response", "expected", "head", "get", "request", "read", "write",
                "fetch", "reserved", "local", "loopback", "access", "bad", "port", "host")
    print(name, [w for w in keywords if w in s.lower()])
PY
  grep -Eio 'connection refused|timed out|not allowed|not permitted|private address|not public|not supported|[0-9]+ bytes|not a multiple|range|http status|reserved|unreachable|too small|too large|invalid|forbidden|unsupported|unexpected|failed|error' seed-result | sort -u >&3 || true
  awk '/"HEAD |"GET / {print $6,$9}' http.log >&3
  exit 1
fi
stage=boot-image
vx disk wait "$boot"
vx disk grow "$boot" 8G
declare -A machine endpoint port
stage=boot
machine[base]=$(vx machine create "$boot" --kind efi --name base --cpus 1 --memory 2G --block "seed=$seed" --net "eth0=$net" --wait --json | jq -er .id)
connect() {
  local name=$1 id info
  id=$(vx port allocate "$range" tcp --to "${machine[$name]}:eth0:22" --from "$address/32" --name "$name-ssh" --json | jq -er .id)
  info=$(vx port get "$id" --json)
  endpoint[$name]=$(jq -er .address <<<"$info")
  port[$name]=$(jq -er .port <<<"$info")
  for i in {1..60}; do
    if remote "$name" true 2>/dev/null; then return; fi
    sleep 2
  done
  echo "SSH unavailable on $name"
  return 1
}
remote() {
  local name=$1
  shift
  ssh -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=accept-new -p "${port[$name]}" "debian@${endpoint[$name]}" "$@"
}
stage=base-ssh
connect base
stage=criu-check
remote base 'sudo cloud-init status --wait && sudo apt-get update -qq && sudo apt-get install -y -qq criu && sudo criu check'
remote base 'sudo tee /opt/probe.py >/dev/null' <"$root/probe.py"
remote base 'sudo mkdir /srv/work && sudo sh -c "echo common > /srv/work/base"'
start() {
  local offset=100000
  if [[ $2 == right ]]; then offset=200000; fi
  if [[ $2 == original ]]; then offset=30000; fi
  remote "$1" "sudo sh -c 'echo $offset > /proc/sys/kernel/ns_last_pid && setsid python3 /opt/probe.py $2 serve </dev/null >/dev/null 2>&1 &'"
  sleep 1
}
stage=ancestor
start base original
sleep 2
point=$(vx machine capture "${machine[base]}" --name ancestor --json | jq -er .id)
vx point wait "$point"
info=$(vx point get "$point" --json)
for name in left right; do
  stage="fork-$name"
  for disk in boot seed; do
    source=$(jq -er --arg d "$disk" '.disks[] | select(.name==$d) | .disk' <<<"$info")
    copy=$(vx disk copy "$source" --name "$name-$disk" --json | jq -er .id)
    vx disk wait "$copy"
    if [[ $disk == boot ]]; then b=$copy; else s=$copy; fi
  done
  machine[$name]=$(vx machine create "$b" --point "$point" --name "$name" --block "seed=$s" --net "eth0=$net" --wait --json | jq -er .id)
  connect "$name"
  remote "$name" "sudo sh -c 'echo $name > /srv/work/$name'"
  start "$name" "$name"
done
stage=prechecks
challenge=$(openssl rand -hex 32)
declare -A proof count pid
for name in original left right; do
  host=$name
  if [[ $name == original ]]; then host=base; fi
  read -r "pid[$name]" "proof[$name]" "count[$name]" < <(remote "$host" "sudo python3 /opt/probe.py $name ask $challenge")
  [[ ${proof[$name]} =~ ^[a-f0-9]{64}$ ]]
done
[[ ${proof[left]} != "${proof[right]}" ]]
[[ ${pid[left]} != "${pid[right]}" && ${pid[left]} != "${pid[original]}" && ${pid[right]} != "${pid[original]}" ]]
for name in left right; do
  stage="dump-$name"
  remote "$name" "sudo mkdir /run/checkpoint && sudo criu dump -t ${pid[$name]} -D /run/checkpoint -o dump.log --leave-running"
  remote "$name" "sudo tar -C / -cf - run/checkpoint srv/work/$name" | remote base "sudo mkdir /run/$name && sudo tar -C /run/$name -xf -"
  stage="restore-$name"
  remote base "sudo cp /run/$name/srv/work/$name /srv/work/ && sudo criu restore -D /run/$name/run/checkpoint -o restore.log --restore-detached"
done
stage=verify
for name in original left right; do
  read -r p h c < <(remote base "sudo python3 /opt/probe.py $name ask $challenge")
  [[ $p == "${pid[$name]}" && $h == "${proof[$name]}" && $c -gt ${count[$name]} ]]
  echo "$name: matching challenge response, counter ${count[$name]} -> $c" >&3
done
remote base 'cd /srv/work && test "$(ls -1 | xargs)" = "base left right" && test "$(cat base left right | xargs)" = "common left right"'
echo 'PASS: one two-donor Virtax process transfer with disjoint files' >&3
