#!/usr/bin/env bash
# Installs a pinned, checksum-verified age release (Linux x86-64) into
# /usr/local/bin. Used by the nightly backup job and by the restore procedure
# (inside the Docker container).
#
# Why not `apt install age`: Help24's backup key is post-quantum (age1pq1...),
# made with age 1.4.0. Post-quantum keys need age 1.3 or newer; Ubuntu 24.04
# and Debian ship 1.1.x, which cannot use them.
#
# To upgrade: change VERSION, download the new linux-amd64 tarball from
# https://github.com/FiloSottile/age/releases, put its sha256 in SHA256.
set -euo pipefail

VERSION=v1.4.0
SHA256=63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd
URL="https://github.com/FiloSottile/age/releases/download/$VERSION/age-$VERSION-linux-amd64.tar.gz"

SUDO=""
[[ $(id -u) -ne 0 ]] && SUDO=sudo

if ! command -v curl >/dev/null; then
  $SUDO apt-get update -q && $SUDO apt-get install -y -q curl ca-certificates
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL "$URL" -o "$tmp/age.tar.gz"
echo "$SHA256  $tmp/age.tar.gz" | sha256sum -c --quiet
tar -xzf "$tmp/age.tar.gz" -C "$tmp"
$SUDO install -m 0755 "$tmp/age/age" "$tmp/age/age-keygen" /usr/local/bin/
age --version
