#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Copy a prebuilt tools or toolchain output into a buildroot.
#
# Usage: install.sh <nix output> <topdir>
set -e

out="$1"
topdir="$(cd "$2"; pwd)"

for dir in staging_dir build_dir; do
	mkdir -p "$topdir/$dir"
	cp -R --no-preserve=mode,ownership --preserve=links "$out/$dir/." "$topdir/$dir/"
done
# --no-preserve=mode drops the executable bits as well
(cd "$out/staging_dir"; find . -type f -perm -0100 -print0) | \
	(cd "$topdir/staging_dir"; xargs -0 -r chmod 755)

# The build ran in another directory.
(cd "$out/staging_dir"; grep -rIlZF /build/openwrt . || true) | \
	(cd "$topdir/staging_dir"; xargs -0 -r sed -i "s,/build/openwrt,$topdir,g")

# The stamps must be newer than the files of the buildroot, and equally old
# among themselves.
ref="$(mktemp)"
find "$topdir"/staging_dir/*/stamp "$topdir/build_dir" -type f -empty -print0 | \
	xargs -0 -r touch -r "$ref"
rm -f "$ref"
