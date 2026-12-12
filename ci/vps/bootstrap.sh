#!/bin/bash
# Debian 13 amd64. Run once as root, with the CI timer and worker stopped.
set -euo pipefail
cd "$(dirname "$0")"
. /etc/os-release
[[ $ID == debian && $VERSION_ID == 13 && $(dpkg --print-architecture) == amd64 ]]
base=/opt/typeflow-ci
install -d -m755 "$base"
[[ ! -e "$base/rootfs" ]]
cache=$(mktemp -d /var/cache/typeflow-ci.XXXXXXXX)
trap 'rm -rf -- "$cache"' EXIT
chmod 755 "$cache"
mkdir -p "$cache"/{lists,archives}/partial
touch "$cache/status"
cat > "$cache/apt.conf" <<CONF
Dir::Etc::sourceparts "-";
Dir::Etc::sourcelist "/etc/apt/sources.list";
Dir::State::lists "$cache/lists";
Dir::State::status "$cache/status";
Dir::Cache::archives "$cache/archives";
Dir::Cache::pkgcache "";
Dir::Cache::srcpkgcache "";
Acquire::Languages "none";
APT::Install-Recommends "false";
#clear APT::Update::Post-Invoke;
#clear APT::Update::Post-Invoke-Success;
CONF
apt-get -c "$cache/apt.conf" update
apt-get -c "$cache/apt.conf" --download-only -y install \
    gcc libc6-dev python3 librime1t64 librime-data dash
bash unpack.sh "$cache/archives"
