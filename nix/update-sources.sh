#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Write nix/sources.json from the Makefiles of tools/ and toolchain/. Run it
# in "nix develop" after "make defconfig", once a version there or the kernel
# version changed. The file covers the versions .config selects.
set -eo pipefail

cd "$(dirname "$0")/.."
export HOST_OS="$(uname)" HOST_ARCH="$(uname -m)" GNU_HOST_NAME="$(scripts/config.guess)"
export TOPDIR="$PWD" OPENWRT_BUILD=1 PATH="$PWD/staging_dir/host/bin:$PATH"

# Prints a JSON member for a file and its hash. Sources that are not on the
# mirror belong to optional tools. They are left out, and make builds these
# tools in the buildroot.
member() {
	if curl -sfIL --retry 3 -o /dev/null "https://sources.cdn.openwrt.org/$1"; then
		printf '\t"%s": "%s"\n' "$1" "$2"
	else
		echo "not on the mirror: $1" >&2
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

# The prebuilt Rust toolchain consists of several files, most of them for the
# architecture of this machine.
rust_sources() {
	set -- $(vals tools/rust PKG_VERSION RUSTC_HOST_ARCH RUST_SRC_HASH \
		RUST_RUSTC_HASH RUST_CARGO_HASH RUST_STD_HASH RUST_LLVM_TOOLS_HASH)
	[ $# -eq 7 ] || { echo "cannot read the hashes of tools/rust" >&2; return 1; }
	member "rust-src-$1.tar.xz" "$3"
	member "rustc-$1-$2.tar.xz" "$4"
	member "cargo-$1-$2.tar.xz" "$5"
	member "rust-std-$1-$2.tar.xz" "$6"
	member "llvm-tools-$1-$2.tar.xz" "$7"
}

# Building LLVM or Rust from source is optional as well.
members="$({
	ls -d tools/*/ toolchain/{binutils,fortify-headers,gcc/final,gdb,kernel-headers,musl,nasm}/ | \
		grep -vxE 'tools/(rust|llvm-bpf)/' | \
		xargs -P "$(nproc)" -I{} bash -c 'source_of {}'
	rust_sources
} | LC_ALL=C sort -u)"
printf '{\n%s\n}\n' "$(sed '$!s/$/,/' <<<"$members")" > nix/sources.json
