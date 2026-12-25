#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Add the input hashes (include/package-dev.mk) to a package index, as the
# apk tag openwrt:input=<hash> of its packages.
#
# devpkg-index.sh <packages.adb> <pkginfo dir> <tmp dir> [<adbsign option>...]
#   Every <pkginfo dir>/*.input holds a line "<apk name> <version> <hash>".
#   Environment: APK

set -eo pipefail

index="$1" info="$2" tmp="$3/devpkg-index"
shift 3

# adbdump adds comments: the schema, signatures and numbers of items
dump() {
	"$APK" adbdump --allow-untrusted "$1" | sed -E -e '/^# /d' -e 's/^(packages|    [a-z-]+): # [0-9]+ items$/\1:/'
}

dump "$index" | awk '
	function flush() {
		if (tag != "")
			print "    tags:\n" tag
		tag = ""
	}
	FILENAME == ARGV[1] {
		if (NF == 3 && $3 ~ /^[0-9a-f]+$/)
			hash[$1 " " $2] = $3
		next
	}
	# adbgen aborts on a line of a multi-line text that starts with "-"
	/^    [a-z-]+:/ { text = /: \|$/ }
	text { sub(/^      -/, "       -") }
	/^  - name: / { flush(); name = $3 }
	/^    version: / && ((name " " $2) in hash) {
		tag = "      - openwrt:input=" hash[name " " $2]
	}
	{ print }
	/^    tags:$/ && tag != "" { print tag; tag = "" }
	END { flush() }
' <(find "$info" -maxdepth 1 -name '*.input' -exec cat {} +) - > "$tmp.new"

"$APK" adbgen "$tmp.new" > "$tmp.adb"
dump "$tmp.adb" | cmp -s - "$tmp.new" || {
	echo "$0: apk changed the content of $index" >&2
	exit 1
}
"$APK" adbsign --allow-untrusted --compression deflate "$@" "$tmp.adb"
mv "$tmp.adb" "$index"
