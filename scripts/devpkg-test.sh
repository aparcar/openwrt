#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Test devpkg-index.sh and devpkg-reuse.sh: devpkg-test.sh [<apk>]

set -e
scripts="$(cd "$(dirname "$0")" && pwd)"
export APK="${1:-$scripts/../staging_dir/host/bin/apk}" ARCH=noarch
APK="$(realpath "$APK")"
dir="$(mktemp -d)"
trap 'rm -rf "$dir"' EXIT
cd "$dir"
mkdir files repo info tmp good bad
echo content > files/file
for key in good bad; do
	openssl ecparam -name prime256v1 -genkey -noout -out $key.pem
	openssl ec -in $key.pem -pubout -out $key/key.pem 2> /dev/null
done
one="$(printf '1%.0s' {1..64})" two="$(printf '2%.0s' {1..64})"

# The description has lines that look like an index, and one adbgen aborts on.
"$APK" mkpkg --info name:foo --info version:1-r1 --info arch:noarch --info tags:other \
	--info "description:"$'text # 3 items\n- item\n  - name: bar\n    tags:' \
	--files files --output repo/foo-1-r1.apk
"$APK" mkpkg --info name:bar --info version:2-r1 --info arch:noarch \
	--files files --output repo/bar-2-r1.apk

# 1: input hash of foo, 2: key
index() {
	echo "foo 1-r1 $1" > info/foo.input
	echo "bar 1-r1 $1" > info/bar.input # of another version
	"$APK" mkndx --allow-untrusted --output repo/packages.adb repo/*.apk > /dev/null
	"$scripts/devpkg-index.sh" repo/packages.adb info tmp --sign-key "$2.pem"
}

# 1: wanted exit status, 2: input hash, 3: keys, 4: package
expect() {
	local ret=0
	KEYS_DIR="$3" "$scripts/devpkg-reuse.sh" fetch "$dir/out" "$2" "$dir/missing" "$dir/repo" \
		-- "pkg:$4" > log 2>&1 || ret=$?
	[ "$ret" = "$1" ] && { [ "$1" != 0 ] || cmp files/file out/pkg/file; } || {
		echo "FAILED (line ${BASH_LINENO[0]}): exit status $ret, not $1" >&2
		cat log >&2
		exit 1
	}
}

index "$one" good
sum="$(sha256sum repo/foo-1-r1.apk)"
"$APK" adbdump --allow-untrusted repo/packages.adb | grep -qx '      - other'
expect 0 "$one" "$dir/good" foo=1-r1
expect 0 "$one" "" foo=1-r1
expect 1 "$two" "$dir/good" foo=1-r1
expect 1 "$one" "$dir/bad" foo=1-r1
expect 1 "$one" "$dir/good" bar=2-r1
expect 1 "$one" "$dir/good" foo=2-r1

# A new input with the same result: another index, the same package
index "$two" good
[ "$sum" = "$(sha256sum repo/foo-1-r1.apk)" ]
expect 0 "$two" "$dir/good" foo=1-r1
expect 1 "$one" "$dir/good" foo=1-r1
echo "all tests passed"
