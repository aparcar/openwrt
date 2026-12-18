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
# (the apk binary) and ARCH (the package architecture) must be set. If
# KEYS_DIR is set, packages must be signed by one of the keys in it,
# otherwise they are not checked.

set -e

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
	*)
		[ -f "$1/packages.adb" ] || {
			echo "$0: no packages.adb in repository $1" >&2
			exit 1
		}
		REPOS+=(--repository "$(cd "$1" && pwd)/packages.adb")
		;;
	esac
	shift
done
[ "$1" = "--" ] && shift
[ $# -gt 0 ] || exit 0

APK_ARGS=(
	--root "$STAGING"
	--arch "$ARCH"
	--no-scripts
	--no-cache
	--no-interactive
	--repositories-file /dev/null
	--force-overwrite
)
[ "$(id -u)" = 0 ] || APK_ARGS+=(--usermode)
if [ -n "$KEYS_DIR" ]; then
	APK_ARGS+=(--keys-dir "$KEYS_DIR")
else
	APK_ARGS+=(--allow-untrusted)
fi

mkdir -p "$STAGING"
[ -d "$STAGING/lib/apk/db" ] || "$APK" "${APK_ARGS[@]}" add --initdb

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

# The files for the SDK: the unstripped copies of the files of the runtime
# packages, the tools for the build host and the package information. They
# replace the files that apk installed from the runtime packages.
for dir in "$STAGING"/usr/share/devpkg/sdk/*/; do
	[ -d "$dir" ] || continue
	cp -a --remove-destination "$dir." "$STAGING/"
done
