#!/bin/bash
# Only use archives downloaded by bootstrap.sh from authenticated Debian sources.
set -euo pipefail
base=/opt/typeflow-ci
install -d -m755 "$base"
[[ ! -e "$base/rootfs" ]]
root=$(mktemp -d "$base/image.XXXXXXXX")
trap 'rm -rf -- "$root"' EXIT
chmod 755 "$root"
for package in "$1"/*.deb; do
    dpkg-deb --threads-max=1 -x "$package" "$root"
done
cd "$root"
for dir in bin sbin lib lib64; do ln -s "usr/$dir" "$dir"; done
ln -s gcc usr/bin/cc
mkdir -p tmp src proc sys dev run
# Avoid SUID/SGID binaries even inside the sandbox.
find usr -type f -perm /6000 -exec chmod a-s {} +
mv -T "$root" "$base/rootfs"
trap - EXIT
