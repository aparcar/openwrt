#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Write nix/sources.json from the Makefiles of toolchain/. Run it
# in "nix develop" after "make defconfig", once a version there or the kernel
# version changed. The file covers the versions .config selects.
set -eo pipefail

cd "$(dirname "$0")/.."
export HOST_OS="$(uname)" HOST_ARCH="$(uname -m)" GNU_HOST_NAME="$(scripts/config.guess)"
export TOPDIR="$PWD" OPENWRT_BUILD=1 PATH="$PWD/staging_dir/host/bin:$PATH"

# Prints a JSON member for a file and its hash.
member() {
	if curl -sfIL --retry 3 -o /dev/null "https://sources.cdn.openwrt.org/$1"; then
		printf '\t"%s": "%s"\n' "$1" "$2"
	else
		echo "not on the mirror: $1" >&2
		return 1
	fi
}

vals() {
	local dir="$1"; shift
	make -s --no-print-directory -r -C "$dir" "${@/#/val.}" 2>/dev/null || true
}

source_of() {
	set -- $(vals "$1" PKG_SOURCE PKG_HASH PKG_MIRROR_HASH)
	[ $# -lt 2 ] || member "$1" "$2"
}
export -f member vals source_of

members="$({
	ls -d toolchain/{binutils,fortify-headers,gcc/final,gdb,kernel-headers,musl,nasm}/ | \
		xargs -P "$(nproc)" -I{} bash -c 'source_of {}'
} | LC_ALL=C sort -u)"
printf '{\n%s\n}\n' "$(sed '$!s/$/,/' <<<"$members")" > nix/sources.json
