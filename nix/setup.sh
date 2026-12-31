#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Build the toolchain of the target in .config with Nix, or fetch it from a
# binary cache, and install it into this buildroot. make
# then starts with the packages and builds only what the output lacks.
set -e

cd "$(dirname "$0")/.."

die() { echo "$0: $*" >&2; exit 1; }

[ "$(uname -s)" = Linux ] || \
	die "the prebuilt toolchain is for Linux only, run make, which builds the toolchain itself"
[ -f .config ] || die "no .config, run make menuconfig first"
grep -q '^CONFIG_AUTOREMOVE=y' .config || \
	die "set CONFIG_AUTOREMOVE=y, the names of the stamps depend on it"

board="$(sed -n 's/^CONFIG_TARGET_BOARD="\(.*\)"/\1/p' .config)"
subtarget="$(sed -n 's/^CONFIG_TARGET_SUBTARGET="\(.*\)"/\1/p' .config)"

# The link in staging_dir keeps the garbage collector away from the store
# paths that the installed toolchain needs.
mkdir -p staging_dir
link="staging_dir/.nix-toolchain"
nix --extra-experimental-features 'nix-command flakes' \
	build -L ".#toolchain-$board-$subtarget" -o "$link"

# make does not notice options that change the toolchain but not its name.
symbols="$(sed -n 's/^[[:space:]]*\(menu\)\{0,1\}config \([A-Za-z0-9_]*\).*/\2/p' \
	$(find toolchain -name 'Config*') | sort -u)"
options() {
	grep -E "^CONFIG_($(paste -sd'|' <<<"$symbols")|TARGET_OPTIMIZATION|CPU_TYPE|ARCH|LIBC|SOFT_FLOAT|EXTRA_OPTIMIZATION)=" "$1" | sort
}
diff <(options "$link/config") <(options .config) >&2 || \
	die "the toolchain options of .config differ from the prebuilt toolchain (<), not installed"

nix/install.sh "$link" .
echo "Installed the toolchain of $board/$subtarget."
