#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Hashes that decide if a prebuilt package can be used instead of building
# it, see include/package-dev.mk.
#
# devpkg-hash.sh interface <tree> <prefix of the target binutils> <staging dir> <topdir>
#   The interface of the files a source package stages (a staging tree, the
#   files below host/ are for the build host): of a shared library its
#   interface (scripts/library-interface.sh), of a static library nothing
#   if a shared one is next to it, of another ELF file or archive its
#   content without debug information, of any other file its content and
#   of a symlink its target. The paths of the build tree are left out, so
#   two trees give the same hash: debug information holds the path of the
#   tree that built it, and other files are compared with the paths of the
#   tree replaced. usr/share/devpkg is left out.
#
# devpkg-hash.sh input <topdir> <package dir> <staging dir> [-s <source>] [-f <file>]... [-c <config symbol>]... [-d <source>]... [-x <word>]...
#   What the build of a source package depends on: the files of its
#   directory, the given files of the build system (the makefiles it reads),
#   the sources of the toolchain and tools/, the directories of the packages
#   whose host builds it needs (of source package <source>, with what these
#   need), the options of .config that change every package, the given
#   config symbols (PKG_CONFIG_DEPENDS), the interface hashes the given
#   sources (build dependencies) staged to
#   <staging dir>/usr/share/devpkg/input/<source>/ and the given words.
#
# devpkg-hash.sh toolchain <topdir>
#   The hash of the sources of the toolchain and tools/.
#   With DEVPKG_INPUT_LOG, the text that is hashed is written to that file.

set -o pipefail
export LC_ALL=C
script_dir="$(cd "$(dirname "$0")" && pwd)"

sha() {
	sha256sum | cut -d' ' -f1
}

interface() {
	local tree="$1" prefix="$2" staging="$3" topdir="$4" file cross target hash

	cd "$tree" || exit 1
	stripped="$(mktemp)"
	trap 'rm -f "$stripped"' EXIT
	# The symbols of kernel modules are only in the tree if the build reused
	# the packages of the source: the build writes them after this hash.
	find . ! -type d ! -path './usr/share/devpkg/*' ! -path './symvers/*' | sort | while IFS= read -r file; do
		if [ -L "$file" ]; then
			target="$(readlink "$file")"
			echo "link:${target//$staging/@S@} $file"
			continue
		fi
		case "$file" in
		./host/*) cross= ;;
		*) cross="$prefix" ;;
		esac
		case "$file" in
		*.so|*.so.*)
			if hash="$("$script_dir/library-interface.sh" "$file" "$cross" | sha)"; then
				echo "lib:$hash $file"
				continue
			fi
			;;
		*.a)
			# The linker takes the shared library if both exist.
			[ -e "${file%.a}.so" ] && continue
			;;
		esac
		case "$(head -c 7 "$file" | od -An -c | tr -d ' ')" in
		177ELF*|'!<arch>')
			if "${cross}strip" --strip-debug -o "$stripped" "$file" 2> /dev/null; then
				echo "bin:$(sha < "$stripped") $file"
				continue
			fi
			;;
		esac
		echo "$(sed -e "s|$staging|@S@|g" -e "s|$topdir|@T@|g" "$file" | sha) $file"
	done | sha
}

# The files of a directory and their hashes. 1: directory
dir_files() {
	(cd "$1" && find -L . -type f ! -path '*/.git/*' ! -path './git-src/*' -print0 |
		sort -z | xargs -0 -r sha256sum)
}

# The sources of the toolchain and the host tools. An SDK has none: its
# build stores this hash in .toolchain-input (target/sdk/Makefile).
# 1: topdir
toolchain() {
	local topdir="$1"

	if [ -d "$topdir/toolchain" ] && [ -d "$topdir/tools" ]; then
		{
			echo "toolchain:"
			dir_files "$topdir/toolchain"
			echo "tools:"
			dir_files "$topdir/tools"
		} | sha
	elif [ -f "$topdir/.toolchain-input" ]; then
		cat "$topdir/.toolchain-input"
	else
		echo unknown
	fi
}

# The directories of the source packages whose host builds the given source
# package needs (Build-Depends: <name>/host), and those that these need
# (Build-Depends/host), from the package metadata. A name that is no
# source package (a tool of tools/) is printed as "unknown <name>".
# 1: package metadata, 2: name of the source package
host_dependencies() {
	awk -v start="$2" '
		function base(path) { sub(/\/Makefile$/, "", path); return path }
		function add(list, dir, words,    i, n, w, a) {
			n = split(words, a, " ")
			for (i = 2; i <= n; i++) {
				w = a[i]
				sub(/.*:/, "", w)
				if (list == "target" && w !~ /\/host$/)
					continue
				sub(/\/host$/, "", w)
				deps[list, dir] = deps[list, dir] " " w
			}
		}
		/^Source-Makefile: / {
			dir = base($2)
			name = dir
			sub(/.*\//, "", name)
			source[name] = dir
		}
		/^Package: / { package[$2] = dir }
		/^Build-Depends: / { add("target", dir, $0) }
		/^Build-Depends\/host: / { add("host", dir, $0) }
		END {
			if (!(start in source))
				exit
			n = split(deps["target", source[start]], queue, " ")
			for (i = 1; i <= n; i++) {
				w = queue[i]
				d = (w in source) ? source[w] : ((w in package) ? package[w] : "")
				if (d == "") {
					print "unknown " w
					continue
				}
				if (d in seen)
					continue
				seen[d] = 1
				print d
				m = split(deps["host", d], more, " ")
				for (j = 1; j <= m; j++)
					queue[++n] = more[j]
			}
		}
	' "$1" | sort -u
}

input() {
	local topdir="$1" pkgdir="$2" staging="$3" opt arg file source=
	local -a files=() symbols=() sources=() words=()

	shift 3
	while getopts "s:f:c:d:x:" opt; do
		case "$opt" in
		s) source="$OPTARG" ;;
		f) files+=("$OPTARG") ;;
		c) symbols+=("$OPTARG") ;;
		d) sources+=("$OPTARG") ;;
		x) words+=("$OPTARG") ;;
		*) exit 1 ;;
		esac
	done

	{
		echo "package:"
		dir_files "$pkgdir"

		# version.mk and kernel.mk differ in an SDK, it writes values
		# to them. The values are hashed where a package uses them.
		echo "build system:"
		for arg in "${files[@]}"; do
			case "$arg" in
			*/include/version.mk|*/include/kernel.mk) echo "${arg#"$topdir"/}" ;;
			*) echo "${arg#"$topdir"/} $(sha < "$arg")" ;;
			esac
		done | sort -u

		echo "toolchain and tools: $(toolchain "$topdir")"

		echo "host build dependencies:"
		if [ -n "$source" ]; then
			host_dependencies "$topdir/tmp/.packageinfo" "$source" | while read -r arg; do
				case "$arg" in
				unknown\ *) echo "$arg" ;;
				*) echo "$arg $(dir_files "$topdir/$arg" | sha)" ;;
				esac
			done
		fi

		# The options that change the build of every package. Not the
		# target: the packages of one architecture are built once.
		echo "config:"
		grep -E '^(# )?CONFIG_(TARGET_ARCH_PACKAGES|CPU_TYPE|CPU_SUBTYPE|TARGET_OPTIMIZATION|EXTRA_OPTIMIZATION|GCC_VERSION|LIBC|LIBC_VERSION|TARGET_SUFFIX|SOFT_FLOAT|IPV6|DEBUG|NO_STRIP|STRIP_[A-Z_]*|USE_[A-Z0-9_]*|PKG_[A-Z0-9_]*)[= ]' \
			"$topdir/.config" | grep -v '_BUILD_SANDBOX[= ]' | sort
		for arg in "${symbols[@]}"; do
			grep -E "^(# )?$arg[= ]" "$topdir/.config" || echo "$arg unset"
		done | sort -u

		echo "build dependencies:"
		for arg in "${sources[@]}"; do
			if [ -d "$staging/usr/share/devpkg/input/$arg" ]; then
				for file in "$staging/usr/share/devpkg/input/$arg"/*; do
					echo "$arg/${file##*/} $(cat "$file")"
				done
			else
				echo "$arg missing"
			fi
		done | sort -u

		echo "other:"
		printf '%s\n' "${words[@]}"
	} | if [ -n "$DEVPKG_INPUT_LOG" ]; then tee "$DEVPKG_INPUT_LOG"; else cat; fi | sha
}

mode="$1"
shift
case "$mode" in
interface) interface "$@" ;;
toolchain) toolchain "$@" ;;
input) input "$@" ;;
*) echo "usage: $0 interface|input|toolchain ..." >&2; exit 1 ;;
esac
