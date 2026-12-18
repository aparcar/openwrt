#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Use prebuilt packages instead of building a source package, see
# include/package-dev.mk.
#
# devpkg-reuse.sh fetch <dir> <input hash> <repository>... -- <spec>... [-- <spec>...]
#   Fetch the prebuilt packages of a source package if the repositories
#   have all of them, built from the same input (apk tag
#   openwrt:input=<hash>), and unpack each to <dir>/<name>/. A spec is
#   <name>:<apk name>=<version>. The packages of the first list are needed,
#   those of the second are used if they exist.
#   Environment: APK, ARCH, KEYS_DIR (without it, signatures are not checked)
#   Exit status: 0 if all needed packages were fetched, 1 if not.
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
repos=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
	repos+=("$1")
	shift
done
[ $# -gt 0 ] && shift
needed=()
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
	needed+=("$1")
	shift
done
[ $# -gt 0 ] && shift
optional=("$@")

[ -n "$APK" ] && [ -n "$ARCH" ] || { echo "APK and ARCH must be set" >&2; exit 2; }

tmp="$dir/tmp"
rm -rf "$dir"
mkdir -p "$tmp/root" "$tmp/apk"

# The package entries of all indexes: "<name> <version> <tags>"
apk_args=(--root "$tmp/root" --arch "$ARCH" --no-interactive --no-cache
	--repositories-file /dev/null)
if [ -n "$KEYS_DIR" ]; then
	apk_args+=(--keys-dir "$KEYS_DIR")
else
	apk_args+=(--allow-untrusted)
fi
n=0
for repo in "${repos[@]}"; do
	n=$((n + 1))
	case "$repo" in
	*://*)
		index="$tmp/index.$n"
		if command -v curl > /dev/null; then
			curl -sfL --connect-timeout 10 -o "$index" "$repo/packages.adb"
		else
			wget -q -T 10 -O "$index" "$repo/packages.adb"
		fi || { log "no index in $repo"; continue; }
		;;
	*)
		index="$repo/packages.adb"
		[ -f "$index" ] || { log "no index in $repo"; continue; }
		;;
	esac
	apk_args+=(--repository "$repo/packages.adb")
	"$APK" adbdump "$index" 2>/dev/null | awk '
		function flush() { if (name != "") print name, version, tags; name = ""; tags = "" }
		/^  - name: / { flush(); name = $3; next }
		/^    version: / { version = $2; next }
		/^    tags:/ { intags = 1; next }
		/^      - / && intags { tags = tags " " $2; next }
		{ intags = 0 }
		END { flush() }
	' >> "$tmp/packages"
done
touch "$tmp/packages"

# 1: spec
lookup() {
	local spec="$1" apkname version
	apkname="${spec#*:}"
	version="${apkname#*=}"
	apkname="${apkname%%=*}"
	awk -v name="$apkname" -v version="$version" -v tag="openwrt:input=$hash" '
		$1 == name && $2 == version { for (i = 3; i <= NF; i++) if ($i == tag) found = 1 }
		END { exit !found }
	' "$tmp/packages"
}

fetch=()
for spec in "${needed[@]}"; do
	lookup "$spec" || { log "no prebuilt ${spec#*:} with input $hash"; exit 1; }
	fetch+=("$spec")
done
for spec in "${optional[@]}"; do
	lookup "$spec" && fetch+=("$spec")
done

# apk checks the signature of the index and the hash of each package.
for spec in "${fetch[@]}"; do
	apkname="${spec#*:}"
	"$APK" "${apk_args[@]}" fetch --output "$tmp/apk" "${apkname%%=*}" > /dev/null || {
		log "cannot fetch ${apkname%%=*}"
		exit 1
	}
done

for spec in "${fetch[@]}"; do
	name="${spec%%:*}"
	apkname="${spec#*:}"
	version="${apkname#*=}"
	apkname="${apkname%%=*}"
	file="$tmp/apk/$apkname-$version.apk"
	[ -f "$file" ] && "$APK" adbdump "$file" 2>/dev/null | grep -qxF "    - openwrt:input=$hash" || {
		log "fetched $apkname is not version $version with input $hash"
		exit 1
	}
	mkdir -p "$dir/$name"
	"$APK" extract --allow-untrusted --destination "$dir/$name" "$file" > /dev/null || {
		log "cannot unpack $file"
		exit 1
	}
	log "using prebuilt $apkname-$version"
done
rm -rf "$tmp"
