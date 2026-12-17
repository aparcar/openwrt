#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Install development packages (see include/package-dev.mk) and what they
# depend on to a staging directory and point the paths in their files to
# this build tree.
#
# usage: devpkg-install.sh <staging dir> <topdir> <repository>... -- <package>...
#
# A repository is a directory holding packages.adb or the URL of one. The
# development packages depend on the packages of their source, so the
# repositories of these are needed as well. The environment variables APK
# (the apk binary) and ARCH (the package architecture) must be set.

set -e

SDK_MARKER="openwrt-sdk-staging"

[ $# -ge 4 ] || {
	echo "usage: $0 <staging dir> <topdir> <repository>... -- <package>..." >&2
	exit 1
}

STAGING="$1"
TOPDIR="$2"
shift 2

: "${APK:?APK is not set}"
: "${ARCH:?ARCH is not set}"

REPOS=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
	case "$1" in
	*://*) REPOS+=(--repository "${1%/packages.adb}/packages.adb") ;;
	*) REPOS+=(--repository "$(cd "$1" && pwd)/packages.adb") ;;
	esac
	shift
done
[ "$1" = "--" ] && shift
[ $# -gt 0 ] || exit 0

APK_ARGS=(
	--root "$STAGING"
	--arch "$ARCH"
	--allow-untrusted
	--no-scripts
	--no-cache
	--no-interactive
	--repositories-file /dev/null
	--force-overwrite
)
[ "$(id -u)" = 0 ] || APK_ARGS+=(--usermode)

mkdir -p "$STAGING"
if [ ! -d "$STAGING/lib/apk/db" ]; then
	"$APK" "${APK_ARGS[@]}" add --initdb
	# <source>-dev-sdk packages, with the tools for the build host and the
	# unstripped libraries, are only installed where this marker is
	# installed (install-if)
	"$APK" "${APK_ARGS[@]}" add --force-non-repository --virtual "$SDK_MARKER"
fi

"$APK" "${APK_ARGS[@]}" "${REPOS[@]}" add "$@"

# Point the absolute paths the files were built with to this tree. Files that
# were fixed already have no placeholder left, so this can run every time.
for list in "$STAGING"/usr/share/devpkg/*.relocate; do
	[ -f "$list" ] || continue
	while read -r file; do
		[ -f "$STAGING/$file" ] || continue
		grep -qF "@OPENWRT_" "$STAGING/$file" || continue
		sed -i -e "s|@OPENWRT_STAGING_DIR@|$STAGING|g" \
			-e "s|@OPENWRT_TOPDIR@|$TOPDIR|g" "$STAGING/$file"
	done < "$list"
done
