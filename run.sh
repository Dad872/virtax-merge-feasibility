#!/usr/bin/env bash
set -euo pipefail
umask 077
exec 3>&1
exec >"$RUNNER_TEMP/private-run.log" 2>&1
stage=host
trap 'rc=$?; echo "Failed at $stage, line $LINENO" >&3; exit "$rc"' ERR
export VIRTAX_VERSION=0.1.21
export TRIAL
[[ $TRIAL =~ ^([1-9]|10)$ ]]
export DB_TRIAL=${DB_TRIAL:-0}
[[ $DB_TRIAL =~ ^[0-3]$ ]]
root=$PWD
tmp=$(mktemp -d)
cd "$tmp"
echo "Source $GITHUB_SHA" >&3
python3 "$root/trials.py" describe "$TRIAL" >&3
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
if (( free_gib < 80 )); then
  echo "Insufficient space for 48 GiB pool and worker reserve: $free_gib GiB" >&3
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
sed -i -E "s/ubuntu@192\.0\.2\.10/$USER@$address/; s/192\.0\.2\.10/$address/g; s/^outside = .*/outside = \"$card\"/; s/^version = .*/version = \"$VIRTAX_VERSION\"/; s/^size = .*/size = \"48GiB\"/" cluster.toml
stage=install
if sudo iptables -nL DOCKER-USER >/dev/null 2>&1; then
  sudo iptables -I DOCKER-USER -s 10.64.0.0/10 -o "$card" -j ACCEPT
  sudo iptables -I DOCKER-USER -d 10.64.0.0/10 -i "$card" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
fi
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

mkdir seed
printf 'instance-id: merge-lab\nlocal-hostname: merge-lab\n' >meta-data
printf '#cloud-config\nssh_authorized_keys:\n  - %s\n' "$(cat ~/.ssh/id_ed25519.pub)" >user-data
genisoimage -quiet -output seed/seed.iso -volid cidata -joliet -rock user-data meta-data
stage=boot-download
boot=$(vx disk from-url https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.raw --name boot --json | jq -er .id)
stage=seed-builder
seed=$(vx disk create 64M --name seed --json | jq -er .id)
helper=$(vx disk from-image docker.io/library/busybox:1.37 --name helper --json | jq -er .id)
vx disk wait "$seed"
vx disk wait "$helper"
builder=$(vx machine create "$helper" --name prepare --memory 512M --block "seed=$seed" --wait --json -- sleep 1800 | jq -er .id)
stage=seed-write
vx machine exec "$builder" --input -- sh -ec '
    test -b /dev/vdb
    test "$(cat /sys/block/vdb/size)" = 131072
    dd of=/dev/vdb bs=2048
    sync
' <seed/seed.iso
stage=release-seed
vx machine stop "$builder" --wait
vx machine remove "$builder"
stage=relay
builder=$(vx machine create "$helper" --name relay --memory 512M --net "eth0=$net" --wait --json -- sleep 1800 | jq -er .id)


stage=boot-image
vx disk wait "$boot"
vx disk grow "$boot" 8G
declare -A machine endpoint
stage=boot
machine[base]=$(vx machine create "$boot" --kind efi --name base --cpus 1 --memory 1G --block "seed=$seed" --net "eth0=$net" --wait --json | jq -er .id)
source "$root/virtax.sh"
stage=base-ssh
connect base
echo "Base guest SSH ready" >&3
stage=cloud-init
remote base 'sudo cloud-init status --wait'
stage=guest-package
if ! remote base 'sudo apt-get -o Acquire::Retries=2 update -qq && sudo apt-get -o Acquire::Retries=2 install -y -qq criu' >apt.log 2>&1; then
  grep -Eio 'temporary failure resolving|could not resolve|unable to locate package|failed to fetch|not enough free space|no space left|unmet dependencies|could not connect|connection timed out|network is unreachable|connection refused|not signed|certificate verification failed|not found|no installation candidate|permission denied|could not get lock|forbidden|not valid yet|expired|timed out|not available' apt.log | sort -u >&3 || true
  echo "Guest package installation failed" >&3
  exit 1
fi
stage=criu-check
remote base 'sudo criu check'
if [[ ${APP_MODE:-} == databases ]]; then
  stage=database-packages
  remote base 'sudo sh -s' <<'DB'
set -eu
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod 755 /usr/sbin/policy-rc.d
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::Retries=2 install -y -qq redis-server postgresql-15 python3-psycopg2
install -d -m 700 -o redis -g redis /run/redis-join /srv/redis-join
install -d -m 700 -o postgres -g postgres /run/pg-join /srv/pgdata
cd /tmp
runuser -u postgres -- /usr/lib/postgresql/15/bin/initdb -D /srv/pgdata -A trust --no-locale
redis-server --version
/usr/lib/postgresql/15/bin/postgres --version
DB
  remote base 'sudo tee /opt/apps.py >/dev/null' <"$root/apps.py"
  echo "Redis and PostgreSQL installed in the common guest" >&3
fi
stage=network
remote base 'sudo sh -s' <<'NET'
set -eu
mkdir -p /etc/systemd/network
cat >/etc/systemd/network/01-virtax-ethernet.network <<'CONF'
[Match]
Type=ether
[Network]
DHCP=ipv4
[DHCPv4]
ClientIdentifier=mac
CONF
systemctl enable --now systemd-networkd
networkctl reload
NET
sleep 3
connect base
remote base 'sudo tee /opt/probe.py >/dev/null' <"$root/probe.py"
for script in filemerge.py cases.py trials.py; do
  remote base "sudo tee /opt/$script >/dev/null" <"$root/$script"
done
remote base "sudo mkdir /srv/work && sudo env TRIAL=$TRIAL python3 /opt/cases.py populate ancestor /srv/work"
start() {
  local offset=100000
  if [[ $2 == right ]]; then offset=200000; fi
  if [[ $2 == original ]]; then offset=30000; fi
  local launch="python3 /opt/probe.py $2 launch"
  if [[ ${APP_MODE:-} == databases && $2 != original ]]; then
    launch="env DB_TRIAL=$DB_TRIAL python3 /opt/apps.py launch $2"
  fi
  openssl rand 32 | remote "$1" "sudo sh -c 'echo $offset > /proc/sys/kernel/ns_last_pid && $launch'"
  sleep 1
}
echo "CRIU check passed" >&3
stage=ancestor
start base original
sleep 2
source "$root/merge.sh"
