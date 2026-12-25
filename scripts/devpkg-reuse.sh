#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Use prebuilt packages instead of building a source package, see
# include/package-dev.mk.
#
# devpkg-reuse.sh fetch <dir> <input hash> <repository>... -- <spec>...
#   Fetch the prebuilt packages of a source package if the repositories
#   have all of them, built from the same input (apk tag
#   openwrt:input=<hash> in the index, see devpkg-index.sh), and unpack each
#   to <dir>/<name>/. A spec is <name>:<apk name>=<version>.
#   Environment: APK, ARCH, KEYS_DIR (without it, signatures are not checked)
#   Exit status: 0 if all packages were fetched, 1 if not.
#
# devpkg-reuse.sh stage <dir> <staging tree> <staging dir> <topdir> <name>...
#   Copy the unpacked development packages to a staging tree, with the files
#   for the SDK below usr/share/devpkg/sdk/<name> at their place and without
#   the files the build creates again, and point their paths to this tree.
#
# devpkg-reuse.sh install <unpacked package> <install dir> <name>
#   Copy an unpacked package to its install directory, without the files
#   that packing creates again.
#
# devpkg-reuse.sh clean <dir> <build dir>
#   Remove the fetched packages, and the build directory if it holds a
#   build from prebuilt packages: it is from another input.

set -o pipefail

log() {
	echo "devpkg-reuse: $*" >&2
}

case "$1" in
stage)
	dir="$2" dest="$3" staging="$4" topdir="$5"
	shift 5
	for name in "$@"; do
		[ -d "$dir/$name" ] || continue
		sdk="usr/share/devpkg/sdk/$name"
		tar -C "$dir/$name" --exclude=./pkginfo --exclude=./usr/share/devpkg -cf - . |
			tar -C "$dest" -xf - || exit 1
		if [ -d "$dir/$name/$sdk" ]; then
			tar -C "$dir/$name/$sdk" --exclude=./pkginfo -cf - . |
				tar -C "$dest" -xf - || exit 1
		fi
		list="$dir/$name/usr/share/devpkg/$name.relocate"
		[ -f "$list" ] || continue
		while read -r file; do
			case "$file" in
			"$sdk"/pkginfo/*) continue ;;
			"$sdk"/*) file="${file#"$sdk"/}" ;;
			usr/share/devpkg/*) continue ;;
			esac
			sed -i -e "s|@OPENWRT_STAGING_DIR@|$staging|g" -e "s|@OPENWRT_TOPDIR@|$topdir|g" \
				"$dest/$file" || exit 1
		done < "$list"
	done
	exit 0
	;;
install)
	pkg="$2" dest="$3" name="$4"
	mkdir -p "$dest"
	cp -fpR "$pkg/." "$dest/" || exit 1
	rm -rf "$dest/lib/apk/packages" "$dest/lib/upgrade/keep.d/$name"
	rmdir "$dest/lib/apk" "$dest/lib/upgrade/keep.d" "$dest/lib/upgrade" 2> /dev/null
	exit 0
	;;
clean)
	dir="$2" build="$3"
	rm -rf "$dir" "$dir".*.mk
	[ ! -f "$build/.devpkg_reused" ] || rm -rf "$build"
	mkdir -p "$(dirname "$dir")"
	exit 0
	;;
fetch)
	;;
*)
	echo "usage: $0 fetch|stage|install|clean ..." >&2
	exit 2
	;;
esac

dir="$2" hash="$3"
shift 3

[ -n "$APK" ] && [ -n "$ARCH" ] || { echo "APK and ARCH must be set" >&2; exit 2; }

tmp="$dir/tmp"
rm -rf "$dir"
mkdir -p "$tmp/root" "$tmp/cache" "$tmp/apk"

# The cache gives query and fetch the same copy of a remote index.
apk=("$APK" --root "$tmp/root" --arch "$ARCH" --no-interactive --cache-dir "$tmp/cache"
	--repositories-file /dev/null --force-missing-repositories)
[ "$(id -u)" = 0 ] || usermode=--usermode
if [ -n "$KEYS_DIR" ]; then
	apk+=(--keys-dir "$KEYS_DIR")
else
	apk+=(--allow-untrusted)
fi
"${apk[@]}" $usermode --no-scripts add --initdb > /dev/null || exit 1
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
	apk+=(--repository "$1/packages.adb")
	shift
done
shift

# Every package of this name and version has the input hash: apk fetch takes any.
# 1: <apk name>=<version>
lookup() {
	"${apk[@]}" query --from none --all-matches --fields name,tags "$1" |
		awk -v name="${1%%=*}" -v tag="openwrt:input=$hash" '
			/^Name: / { own = ($2 == name); found += own }
			/^Tags: / && own { for (i = 2; i <= NF; i++) if ($i == tag) { same++; break } }
			END { exit !(found && found == same) }
		'
}

for spec in "$@"; do
	lookup "${spec#*:}" || { log "no prebuilt ${spec#*:} with input $hash"; exit 1; }
done
"${apk[@]}" fetch --output "$tmp/apk" "${@#*:}" > /dev/null || {
	log "cannot fetch ${*#*:}"
	exit 1
}
for spec in "$@"; do
	apkname="${spec#*:}"
	# A local index is not cached and can change before the fetch.
	lookup "$apkname" || { log "$apkname changed during the fetch"; exit 1; }
	mkdir -p "$dir/${spec%%:*}"
	"$APK" extract --allow-untrusted --destination "$dir/${spec%%:*}" \
		"$tmp/apk/${apkname%%=*}-${apkname#*=}.apk" > /dev/null || {
		log "cannot unpack $apkname"
		exit 1
	}
	log "using prebuilt $apkname"
done
rm -rf "$tmp"
