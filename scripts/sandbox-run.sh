#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Copyright (C) 2026 John Crispin <john@phrozen.org>
#
# Run the make of one package and build variant in a sandbox. The sandbox
# sees the declared build dependencies only, as dev packages that apk
# installs. This script is the trusted side: it fills the sandbox, it checks
# the results, and it takes them out of the sandbox.
#
# Usage: sandbox-run.sh <make command> <target>
# Environment: SB_ID SB_SUBDIR SB_VARIANT SB_DEPS SB_DIR SB_TOPDIR SB_CROSS
#              SB_STAGING_DIR SB_BUILD_DIR SB_TMP_DIR SB_HOST_DIR SB_DL_DIR
#              SB_HOSTPKG_DIR SB_HOST_BUILD_DIR
#              SB_SIGN_KEY
#              SB_RO_DIRS (directories outside of the tree to read, the
#              local repositories of prebuilt packages)
#              SB_DL_TIMEOUT (seconds for the download step, default 3600)
#              SB_BACKEND (overlay or private, see below)
#
# There are two ways to give a build its own view of the tree:
#
# overlay  (Linux, the default there) Every build sees the real paths. bwrap
#          puts an overlay on each directory that a build writes to, and the
#          upper layer of the overlay holds what the build wrote.
#
# private  (macOS, the default there) A build gets its own copy of each such
#          directory at another path, and make gets these paths as variables:
#          a staging directory with the base and its dev packages, empty build
#          and output directories. The copy is a clone where the file system
#          can clone files (APFS, btrfs, XFS). sandbox-exec on macOS, bwrap on
#          Linux, lets the build write to its copies only. After the build,
#          the difference to the copy before the build is the upper layer, so
#          the checks and the export are the same for both ways. A text file
#          or a symlink that holds the path of a copy gets the real path in
#          the upper layer, and the path of the copy in the copy.
#
# The dev package of a target build is its development package <source>-dev
# (include/package-dev.mk), see dev_package_take.

set -e -o pipefail

# The sandbox has the tree at its real path only. The working directory can be
# a path through a symlink outside of the tree (the shared work directory of
# the buildbot), which does not exist in the sandbox: use the real path.
cd -P .

host_root_dirs="usr bin sbin lib lib32 lib64 libx32 etc opt"
setup_error=125

host_os="$(uname -s)"
backend="${SB_BACKEND:-}"
[ -n "$backend" ] || case "$host_os" in
	Darwin) backend=private ;;
	*) backend=overlay ;;
esac
case "$backend/$host_os" in
overlay/Linux|private/Linux|private/Darwin) ;;
*)
	echo "sandbox: the $backend sandbox does not run on $host_os" >&2
	exit "$setup_error"
	;;
esac

# fakeroot (tools/fakeroot) talks to its daemon faked over TCP on 127.0.0.1.
# Seatbelt has no network namespace: a sandbox without network may listen
# on the ports in FAKED_PORTS only, and faked-pool starts faked on one of
# them.
if [ "$host_os" = Darwin ]; then
	export FAKED_PORTS="${FAKED_PORTS:-20100-20131}"
	[[ "$FAKED_PORTS" =~ ^[0-9]+-[0-9]+$ ]] || {
		echo "sandbox: FAKED_PORTS=$FAKED_PORTS is not a port range such as 20100-20131" >&2
		exit "$setup_error"
	}
fi

# The real paths of the feeds that are links to directories outside of the
# tree. If the sandbox cannot see a feed, the scan loses its packages without
# an error, so this is an error of the setup and not of a package.
feed_dirs_list() {
	local entry real

	for entry in "$SB_TOPDIR"/feeds/*; do
		[ -L "$entry" ] || continue
		# A feed name is a word. The names with a dot are index files.
		case "${entry##*/}" in *.*) continue ;; esac
		real="$(realpath "$entry" 2>/dev/null)" &&
			[ -d "$real" ] && [ -r "$real" ] && [ -x "$real" ] || {
			echo "sandbox: cannot read the feed $entry -> $(readlink "$entry")" >&2
			exit "$setup_error"
		}
		echo "$real"
	done
}

# A Seatbelt profile for sandbox-exec on macOS. The build reads the system,
# the tree and the directories in SB_RO_DIRS, and it writes the directories
# that are the arguments. Seatbelt matches the real path of a file, so every
# path here is a real path. A later rule wins over an earlier one.
# 1: "net" for a sandbox with network access, rest: directories to write
seatbelt_profile() {
	local net="$1" path
	shift

	cat <<-'EOF'
	(version 1)
	(deny default)
	(allow process-exec* process-fork process-info* signal sysctl-read)
	(allow ipc-posix* user-preference-read)
	;; libSystem needs services such as opendirectoryd for getpwuid.
	(allow mach-lookup)
	;; Metadata of every path, so that a lookup can walk to an allowed path.
	(allow file-read-metadata)
	(allow file-read-data (literal "/"))
	(allow file-read* (subpath "/private/var/select"))
	(allow file-read*
	    (subpath "/System") (subpath "/Library") (subpath "/usr")
	    (subpath "/bin") (subpath "/sbin") (subpath "/opt")
	    (subpath "/private/etc") (subpath "/private/var/db/dyld")
	    (subpath "/private/var/db/timezone")
	    (subpath "/Applications/Xcode.app")
	    (subpath "/Applications/Xcode-beta.app"))
	(deny file-read*
	    (subpath "/Library/Keychains") (subpath "/private/etc/ssh")
	    (subpath "/private/etc/sudoers.d") (literal "/private/etc/sudoers")
	    (literal "/private/etc/master.passwd"))
	(allow file-read* file-write* file-ioctl (subpath "/dev"))
	;; Seatbelt has no private /tmp. TMPDIR points into the private copy,
	;; but some tools take /tmp in any case.
	(allow file-read* file-write* (subpath "/private/tmp") (subpath "/private/var/tmp"))
	EOF
	for path in "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)" \
		"$(getconf DARWIN_USER_CACHE_DIR 2>/dev/null)"; do
		path="$(realpath "$path" 2>/dev/null)" || continue
		echo "(allow file-read* file-write* (subpath \"$path\"))"
	done
	for path in "$SB_TOPDIR" $(feed_dirs_list) $SB_RO_DIRS ${dl_dir:+"$dl_dir"}; do
		path="$(realpath "$path" 2>/dev/null)" || continue
		echo "(allow file-read* (subpath \"$path\"))"
	done
	for path in "$@"; do
		path="$(realpath "$path")"
		echo "(allow file-read* file-write* (subpath \"$path\"))"
	done
	for path in "$SB_TOPDIR/key-build" "$SB_TOPDIR/private-key.pem"; do
		[ -e "$path" ] || continue
		echo "(deny file-read* file-write* (literal \"$(realpath "$path")\"))"
	done
	if [ -n "$net" ]; then
		echo "(allow network* system-socket)"
		return
	fi
	echo "(deny network*)"
	for ((path = ${FAKED_PORTS%-*}; path <= ${FAKED_PORTS#*-}; path++)); do
		echo "(allow network* (local ip \"localhost:$path\") (remote ip \"localhost:$path\"))"
	done
}

# The host tools outside of the tree and of the system directories. The
# prerequisite check links the tools that it finds into the host directory,
# and a compiler can be a wrapper script in the home directory (the ccache
# wrapper of the buildbot).
host_tools_list() {
	local entry dir

	find "${SB_HOST_DIR:-$SB_TOPDIR/staging_dir/host}/bin" -maxdepth 1 \
		-type l -lname '/*' -printf '%l\n' 2>/dev/null | sort -u |
	while read -r entry; do
		[ -f "$entry" ] || continue
		case "$entry" in "$SB_TOPDIR"/*) continue ;; esac
		for dir in $host_root_dirs; do
			case "$entry" in "/$dir"/*) continue 2 ;; esac
		done
		echo "$entry"
	done
}

# The sandbox sees the system directories of the host, the tree and the host
# tools that the tree links to, all of them read-only. It does not see the
# rest of the home directory or other trees.
root_args_set() {
	local entry real

	args=(--tmpfs /)
	for entry in $host_root_dirs; do
		if [ -L "/$entry" ]; then
			args+=(--symlink "$(readlink "/$entry")" "/$entry")
		elif [ -d "/$entry" ]; then
			args+=(--ro-bind "/$entry" "/$entry")
		fi
	done
	args+=(
		--dev /dev
		--proc /proc
		--tmpfs /tmp
		--tmpfs /var/tmp
		--tmpfs "$HOME"
		--ro-bind "$SB_TOPDIR" "$SB_TOPDIR"
	)
	while read -r entry; do
		args+=(--ro-bind "$entry" "$entry")
	done < <(host_tools_list)
	# A src-link feed is a link to a directory outside of the tree.
	real="$(feed_dirs_list)" || exit
	for entry in $real; do
		args+=(--ro-bind "$entry" "$entry")
	done
	for entry in $SB_RO_DIRS; do
		if [ -d "$entry" ]; then
			args+=(--ro-bind "$entry" "$entry")
		fi
	done
}

# The metadata scan and the prerequisite check run the Makefile of a
# package. They need no network, and what they write to the tmp directory
# is not kept. The scripts of the packages in a root file system need write
# access to that directory only.
case "$1" in
--scan|--rootfs)
	: "${SB_TOPDIR:?}"
	if [ "$host_os" = Darwin ]; then
		# Seatbelt cannot drop what the scan writes to the tmp directory.
		dirs=("$SB_TOPDIR/tmp")
		if [ "$1" = --rootfs ]; then
			dirs+=("$2")
			shift
		fi
		shift
		mkdir -p "$SB_TOPDIR/tmp"
		exec sandbox-exec -p "$(seatbelt_profile "" "${dirs[@]}")" "$@"
	fi
	root_args_set
	mkdir -p "$SB_TOPDIR/tmp"
	args+=(--overlay-src "$SB_TOPDIR/tmp" --tmp-overlay "$SB_TOPDIR/tmp")
	if [ "$1" = --rootfs ]; then
		args+=(--bind "$2" "$2")
		shift
	fi
	shift
	exec bwrap "${args[@]}" --unshare-net --unshare-pid --unshare-ipc \
		--die-with-parent --chdir "$PWD" "$@"
	;;
esac

: "${SB_ID:?}" "${SB_SUBDIR:?}" "${SB_DIR:?}" "${SB_TOPDIR:?}"
: "${SB_STAGING_DIR:?}" "${SB_BUILD_DIR:?}" "${SB_TMP_DIR:?}"
: "${SB_HOST_DIR:?}" "${SB_DL_DIR:?}" "${SB_HOSTPKG_DIR:?}" "${SB_HOST_BUILD_DIR:?}"

# The make target is the last argument that is not a variable assignment.
# The build system adds "SILENT=" behind the target if BUILD_LOG is set.
target_index=$#
while [ "$target_index" -gt 1 ]; do
	case "${!target_index}" in
	*=*) target_index=$((target_index - 1)) ;;
	*) break ;;
	esac
done
target="${!target_index}"
make_cmd=("${@:1:$((target_index - 1))}" "${@:$((target_index + 1))}")

apk="$SB_HOST_DIR/bin/apk"
priv="$SB_DIR/$SB_ID"
repo="$SB_DIR/repo"
base="$SB_DIR/base"
bin_dir="$SB_TOPDIR/bin"
dl_dir="$(readlink -f "$SB_DL_DIR")"
dev_name="$SB_ID-dev"
view="$priv/view"
layers="staging hostpkg build hostbuild tmp bin dl"
core_version_owners="package/base-files package/libs/toolchain package/toolchain package/kernel/linux"
dl_timeout="${SB_DL_TIMEOUT:-3600}"
violations=0
time_last="${EPOCHREALTIME/./}"

log() {
	echo "sandbox[$SB_ID]: $*" >&2
}

fail() {
	log "$*"
	exit 1
}

violation() {
	log "violation: $*"
	echo "$SB_ID: $*" >> "$SB_DIR/violations.log"
	violations=$((violations + 1))
}

time_log() {
	local now="${EPOCHREALTIME/./}"

	echo "$SB_ID $target $1 $(((now - time_last) / 1000))" >> "$SB_DIR/time.log"
	time_last="$now"
}

lock_take() {
	exec 8>"$SB_DIR/.lock"
	flock 8
}

lock_take_shared() {
	exec 8>"$SB_DIR/.lock"
	flock -s 8
}

lock_release() {
	exec 8>&-
}

# The names that the source package can use, from the package metadata.
# Line format: "apk <name>" for a binary package, "info <name>" for a name
# with files in pkginfo.
names_list() {
	local makefile

	makefile="$(readlink -f "$SB_TOPDIR/$SB_SUBDIR")/Makefile"
	awk -v top="$SB_TOPDIR/" -v subdir="$SB_SUBDIR/Makefile" -v real="${makefile#"$(readlink -f "$SB_TOPDIR")"/}" '
		function flush() {
			if (name == "")
				return
			sep = (abi != "" && name !~ /^kmod-/ && name ~ /[0-9]$/) ? "-" : ""
			print "apk " name (name ~ /^kmod-/ ? "" : sep abi)
			print "info " name
			print "pkg " name
			name = ""
			abi = ""
		}
		/^Source-Makefile: / { flush(); own = ($2 == subdir || $2 == real) }
		!own { next }
		/^Package: / { flush(); name = $2 }
		/^ABI-Version: / { abi = $2 }
		/^Provides: / {
			for (i = 2; i <= NF; i++) {
				sub(/^@/, "", $i)
				print "info " $i
			}
		}
		END { flush() }
	' "$SB_TMP_DIR/.packageinfo" > "$priv/names.tmp"

	# The Makefile hides the kernel package from the metadata scan.
	[ "$SB_SUBDIR" != package/kernel/linux ] ||
		printf '%s\n' "apk kernel" "info kernel" "pkg kernel" "info kernel-any" >> "$priv/names.tmp"

	# The development packages of the source (include/package-dev.mk).
	local src="${SB_SUBDIR##*/}" dev
	for dev in "$src" ${SB_VARIANT:+"$src-$SB_VARIANT"}; do
		[ "$dev" != "$src-__default" ] || continue
		printf 'apk %s\n' "$dev-dev" >> "$priv/names.tmp"
	done

	sort -u "$priv/names.tmp" > "$priv/names"
	rm -f "$priv/names.tmp"
}

name_allowed() {
	grep -qxF "$1 $2" "$priv/names"
}

# The ABI version of a package can depend on the configuration, and the
# package metadata does not have that value. Take a name that starts with a
# package name of this source package, if no package of the metadata has
# that name and no package has a longer name that it starts with.
apk_name_allowed() {
	local name="$1" pkg own=

	name_allowed apk "$name" && return 0
	name_allowed pkg "$name" && return 0
	while read -r _ pkg; do
		[ "${name#"$pkg"}" != "$name" ] && [ "${#pkg}" -gt "${#own}" ] && own="$pkg"
	done < <(grep '^pkg ' "$priv/names")
	[ -n "$own" ] || return 1

	! awk -v name="$name" -v own_length="${#own}" '
		function check() {
			if (pkg == "")
				return
			if (pkg == name || pkg abi == name || pkg "-" abi == name)
				taken = 1
			if (index(name, pkg) == 1 && length(pkg) > own_length)
				taken = 1
			abi = ""
		}
		/^Package: / { check(); pkg = $2 }
		/^ABI-Version: / { abi = $2 }
		END { check(); exit !taken }
	' "$SB_TMP_DIR/.packageinfo"
}

# The build variants of one source package install the same paths. The
# last variant that builds owns the path, as in a build without a sandbox.
# 1: path in a dev package
variant_owns() {
	local path="$1" name

	[ -n "$variants_known" ] || variants="$(grep -lxF "$SB_SUBDIR" "$repo"/*.subdir 2>/dev/null |
		sed 's|.*/||; s|\.subdir$||' | grep -vxF "$dev_name" || true)"
	variants_known=1
	for name in $variants; do
		path="$path" awk '
			substr($0, index($0, " ") + 1) == ENVIRON["path"] { found = 1; exit }
			END { exit !found }
		' "$repo/$name.files" && return 0
	done
	return 1
}

# The base is the content of the staging directory before the first package
# build. It must not hold files of a package, because every sandbox sees it.
base_create() {
	[ -d "$base" ] && return
	lock_take
	if [ ! -d "$base" ]; then
		[ -z "$(ls "$SB_STAGING_DIR/packages" 2>/dev/null)" ] ||
			fail "$SB_STAGING_DIR holds package files, remove it and build_dir first"
		rm -rf "$base.tmp"
		cp -a "$SB_STAGING_DIR" "$base.tmp"
		mv "$base.tmp" "$base"
	fi
	lock_release
}

# The dependencies of the source packages form cycles, because they include
# the runtime dependencies. Make drops one edge of a cycle, and the package
# then builds before that dependency. In a clean build, the dev package of
# that dependency does not exist yet. In a later build it exists, and its
# closure holds this package. Both cases must give the same sandbox.
deps_available() {
	local dep

	for dep in $SB_DEPS; do
		if [ -f "$repo/$dep.apk" ] && ! grep -qxF "$dev_name" "$repo/$dep.closure"; then
			echo "$dep"
		else
			echo "$SB_ID: $dep" >> "$SB_DIR/dropped-deps.log"
		fi
	done
}

closure_list() {
	local dep

	for dep in $deps; do
		echo "$dep"
		cat "$repo/$dep.closure"
	done | sort -u
}

# The files below pkginfo and the root directory have more than one writer
# by design: the providers of one virtual name, and packages that conflict
# at run time. Every other file must come from one dev package only.
closure_conflicts_check() {
	local closure="$1" name

	# A path can hold spaces, so the path is the first field of a line
	# with tabs between the fields.
	for name in $closure; do
		awk -v name="$name" -v subdir="$(cat "$repo/$name.subdir" 2>/dev/null || echo "$name")" '{
			space = index($0, " ")
			print substr($0, space + 1) "\t" substr($0, 1, space - 1) "\t" name "\t" subdir
		}' "$repo/$name.files"
	done | { grep -v -e '^\./target/pkginfo/' -e '^\./target/root-[^/]*/' || true; } |
		LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k3,3 | awk -F '\t' '
			$1 == path && $2 != hash && $4 != subdir { print path ": " owner " and " $3; bad = 1 }
			{ path = $1; hash = $2; owner = $3; subdir = $4 }
			END { exit bad }
		' > "$priv/deps.conflicts" && return

	while read -r name; do
		violation "build dependencies ship different files: $name"
	done < "$priv/deps.conflicts"
	fail "the dev packages of the build dependencies are in conflict"
}

# apk gives every file of a dev package the same time, so that the package
# does not change if its content does not change. Make can then not see that
# a file of a build dependency changed. The hash of the dev packages shows
# it: if it changes, build the package again from the start.
stamps_drop() {
	find "$priv/build" "$priv/hostbuild" -maxdepth 4 -type f \
		\( -name '.prepared*' -o -name '.configured*' -o -name '.built' \) -delete
}

deps_populate() {
	local closure key name dir

	closure="$(closure_list)"
	key="$(for name in $closure; do echo "$name $(cat "$repo/$name.ifhash")"; done | sha256sum)"
	[ "$key" = "$(cat "$priv/deps.key" 2>/dev/null)" ] && return

	[ ! -f "$priv/deps.key" ] || stamps_drop
	rm -rf "$priv/deps" "$priv/deps.key"
	mkdir -p "$priv/deps"
	if [ -n "$closure" ]; then
		closure_conflicts_check "$closure"
		lock_take_shared
		for name in $closure; do
			dir="$(store_dir "$name")"
			[ -n "$dir" ] && [ -d "$dir" ] || fail "no unpacked dev package $name"
			cp -alf "$dir/." "$priv/deps/"
		done
		lock_release
	fi
	echo "$key" > "$priv/deps.key"
}

# apk unpacks each dev package once. The sandbox of a consumer gets hard
# links to these files, because a copy of every build dependency for every
# package takes most of the disk space of a build. The files are a lower
# layer of an overlay, so no build can write to them.
# 1: dev package name
store_dir() {
	local name="$1" hash dir

	read -r hash _ < "$repo/$name.sha256"
	dir="$SB_DIR/store/$name-$hash"
	if [ ! -d "$dir" ]; then
		rm -rf "$dir.$$"
		mkdir -p "$dir.$$"
		if [ -f "$repo/$name.devpkg" ]; then
			devpkg_unpack "$repo/$name.apk" "$(cat "$repo/$name.devpkg")" "$dir.$$" \
				"$SB_STAGING_DIR"
		else
			"$apk" extract --allow-untrusted --destination "$dir.$$" "$repo/$name.apk" \
				> "$priv/deps.log" 2>&1 || {
					cat "$priv/deps.log" >&2
					fail "apk failed to unpack the dev package $name"
				}
		fi
		[ ! -f "$repo/$name.image" ] ||
			tar -C "$dir.$$/target" -xf "$repo/$name.image" ||
			fail "cannot unpack the image files of $name"
		mv -T "$dir.$$" "$dir" 2>/dev/null || rm -rf "$dir.$$"
	fi
	echo "$dir"
}

# With CONFIG_SDK_DEVPKGS the SDK does not build the build dependencies
# that have development packages (package/Makefile), SB_DEVDEPS names
# these. The sandbox takes them, and the development packages that they
# depend on, from the repositories in SB_DEVPKG_REPOS to its own repository,
# and the build gets them as the dev packages of the dependencies that the
# SDK built. A development package that a build of the SDK made is not
# taken from a repository.

# 1: name of a dev package, or a name that one of the repository provides
devpkg_resolve() {
	if [ -f "$repo/$1.apk" ]; then
		echo "$1"
	elif [ -f "$repo/$1.provider" ]; then
		cat "$repo/$1.provider"
	else
		return 1
	fi
}

# The fields of a package: "name <name>", "depend <name>", "provide <name>"
# and "tag <tag>".
# 1: package file
devpkg_fields() {
	"$apk" adbdump "$1" < /dev/null 2>/dev/null | awk '
		/^info:/ { info = 1; next }
		/^[^ ]/ { info = 0 }
		!info { next }
		/^  [a-z-]*:/ { field = $1; sub(/:$/, "", field) }
		field == "name" && /^  name: / { print "name " $2 }
		/^    - / && (field == "depends" || field == "provides" || field == "tags") {
			value = $2
			if (field != "tags")
				sub(/[<>=~].*/, "", value)
			print substr(field, 1, length(field) - 1) " " value
		}
	'
}

# apk with the repositories of SB_DEVPKG_REPOS. Its database and the cache
# of the indexes are shared by all builds, under the lock.
devpkg_apk_setup() {
	local name

	devpkg_dir="$SB_DIR/devpkgs"
	devpkg_apk=("$apk" --root "$devpkg_dir/root" --arch "$SB_ARCH"
		--cache-dir "$devpkg_dir/cache" --no-interactive --repositories-file /dev/null)
	if [ -n "$SB_DEVPKG_KEYS" ]; then
		devpkg_apk+=(--keys-dir "$SB_DEVPKG_KEYS")
	else
		devpkg_apk+=(--allow-untrusted)
	fi
	devpkg_add=(--no-scripts)
	[ "$(id -u)" = 0 ] || devpkg_add+=(--usermode)
	devpkg_repos=()
	for name in $SB_DEVPKG_REPOS; do
		case "$name" in
		*://*) devpkg_repos+=(--repository "${name%/packages.adb}/packages.adb") ;;
		*)
			[ -f "$name/packages.adb" ] || fail "no packages.adb in the repository $name"
			devpkg_repos+=(--repository "$name/packages.adb")
			;;
		esac
	done
}

# Once in a run of make, read the indexes of the repositories again. If they
# changed, or the repositories, drop the dev packages taken from them: the
# builds take them again, and a build whose dev packages changed builds
# again.
devpkgs_refresh() {
	local key name

	[ -n "$SB_RUN" ] && [ "$(cat "$devpkg_dir/run" 2>/dev/null)" = "$SB_RUN" ] && return 0
	rm -rf "$devpkg_dir/root" "$devpkg_dir/cache"
	mkdir -p "$devpkg_dir/root" "$devpkg_dir/cache"
	{
		"${devpkg_apk[@]}" "${devpkg_add[@]}" add --initdb &&
			"${devpkg_apk[@]}" "${devpkg_repos[@]}" update
	} > "$devpkg_dir/log" 2>&1 || return 1
	key="$({
		printf '%s\n' $SB_DEVPKG_REPOS
		for name in $SB_DEVPKG_REPOS; do
			case "$name" in *://*) ;; *) sha256sum < "$name/packages.adb" ;; esac
		done
		cd "$devpkg_dir/cache" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
	} | sha256sum)"
	if [ "$key" != "$(cat "$devpkg_dir/key" 2>/dev/null)" ]; then
		for name in "$repo"/*.devdeps; do
			[ -f "$name" ] || continue
			name="${name%.devdeps}"
			rm -f "$name".{apk,image,sha256,ifhash,devpkg,subdir,devdeps,files,closure}
		done
		for name in "$repo"/*.provider; do
			[ -f "$name" ] || continue
			[ -f "$repo/$(cat "$name").apk" ] || rm -f "$name"
		done
		[ ! -f "$devpkg_dir/key" ] ||
			echo "$SB_ID: the repositories changed, the dev packages are taken again" >> "$SB_DIR/devpkgs.log"
		echo "$key" > "$devpkg_dir/key"
	fi
	[ -z "$SB_RUN" ] || echo "$SB_RUN" > "$devpkg_dir/run"
}

devpkgs_fetch() {
	local name file fields dep dir tmp="$priv/fetch" errors="" readable=1
	local -a missing=() names=() fetched=() wanted=()

	[ -n "$SB_DEVDEPS" ] || return 0
	lock_take
	devpkg_apk_setup
	devpkgs_refresh || {
		cat "$devpkg_dir/log" >&2
		log "warning: cannot read the indexes of$(printf ' %s' $SB_DEVPKG_REPOS)"
		readable=
	}

	# The dev packages of the build dependencies and those in the closures
	# of the dev packages that the SDK built, which a refresh can drop.
	# shellcheck disable=SC2206
	wanted=($SB_DEVDEPS)
	for name in $SB_DEPS $SB_DEVDEPS; do
		name="$(devpkg_resolve "$name")" || continue
		# shellcheck disable=SC2207
		[ ! -f "$repo/$name.closure" ] || wanted+=($(cat "$repo/$name.closure"))
	done
	for name in "${wanted[@]}"; do
		devpkg_resolve "$name" > /dev/null ||
			[[ " ${missing[*]} " == *" $name "* ]] || missing+=("$name")
	done
	if [ "${#missing[@]}" = 0 ]; then
		lock_release
		return 0
	fi
	[ -n "$readable" ] || {
		lock_release
		fail "cannot take the development packages ${missing[*]}, the repositories cannot be read"
	}

	# The solver of apk picks the packages, as it would install them
	# without the sandbox: what the development packages depend on, and one
	# of the providers of a name that more than one package provides. The
	# build variants of a source provide the same name, so the solver takes
	# one dependency at a time.
	rm -rf "$tmp"
	mkdir -p "$tmp/out"
	for dep in "${missing[@]}"; do
		if ! "${devpkg_apk[@]}" "${devpkg_add[@]}" "${devpkg_repos[@]}" add --simulate "$dep" \
			> "$tmp/log" 2>&1; then
			sed 's/^/  /' "$tmp/log" >&2
			errors="$errors $dep"
			continue
		fi
		for name in $(sed -n 's/^( *[0-9]*\/[0-9]*) Installing \([^ ]*\) (.*/\1/p' "$tmp/log"); do
			# Development packages are named <source>[-<variant>]-dev.
			case "$name" in *-dev) ;; *) continue ;; esac
			[ -f "$repo/$name.apk" ] || [[ " ${names[*]} " == *" $name "* ]] ||
				names+=("$name")
		done
	done
	if [ -n "$errors" ]; then
		lock_release
		log "the repositories$(printf ' %s' $SB_DEVPKG_REPOS) do not have the development packages$errors."
		log "The build that made them did not build these packages, or they need packages that it did not build."
		fail "Deselect the packages that need them in this SDK, or add a repository that has them."
	fi
	if [ "${#names[@]}" -gt 0 ]; then
		"${devpkg_apk[@]}" "${devpkg_repos[@]}" fetch --output "$tmp/out" "${names[@]}" \
			> "$tmp/log" 2>&1 || {
				cat "$tmp/log" >&2
				lock_release
				fail "cannot fetch the development packages ${names[*]}"
			}
	fi

	for file in "$tmp/out"/*.apk; do
		[ -f "$file" ] || continue
		fields="$(devpkg_fields "$file")"
		grep -q '^tag openwrt:devpkg=' <<< "$fields" || continue
		dep="$(sed -n 's/^name //p' <<< "$fields")"

		sha256sum < "$file" > "$repo/$dep.sha256"
		cp "$repo/$dep.sha256" "$repo/$dep.ifhash"
		echo "$dep" > "$repo/$dep.devpkg"
		sed -n 's/^tag openwrt:devpkg=/devpkg:/p' <<< "$fields" > "$repo/$dep.subdir"
		# The dev packages that it depends on: the others are the packages
		# of its source and their dependencies.
		sed -n 's/^depend //p' <<< "$fields" | grep -- '-dev$' > "$repo/$dep.devdeps" || true
		for name in $(sed -n 's/^provide //p' <<< "$fields"); do
			# The first provider stays, so that every build gets the
			# same one.
			[ -f "$repo/$name.apk" ] || [ -f "$repo/$name.provider" ] ||
				echo "$dep" > "$repo/$name.provider"
		done
		cp "$file" "$repo/$dep.apk"
		dir="$(store_dir "$dep")"
		(
			cd "$dir"
			find . -type f -print0 | xargs -0 -r sha256sum | sed 's/  / /'
			find . -type l -printf 'link:%l %p\n'
		) > "$repo/$dep.files"
		fetched+=("$dep")
		log "took the development package $dep from the repositories"
		echo "$SB_ID: $dep" >> "$SB_DIR/devpkgs.log"
	done

	for name in "${fetched[@]}"; do
		devpkg_closure "$name" | grep -vxF "$name" > "$repo/$name.closure" || true
	done
	lock_release
	rm -rf "$tmp"
}

# 1: dev package
devpkg_closure() {
	local -A visited=()
	local -a todo=("$1")
	local name dep

	while [ "${#todo[@]}" -gt 0 ]; do
		name="${todo[0]}"
		todo=("${todo[@]:1}")
		[ -z "${visited[$name]}" ] || continue
		visited[$name]=1
		echo "$name"
		if [ -f "$repo/$name.devdeps" ]; then
			for dep in $(cat "$repo/$name.devdeps"); do
				dep="$(devpkg_resolve "$dep")" || continue
				todo+=("$dep")
			done
		elif [ -f "$repo/$name.closure" ]; then
			# shellcheck disable=SC2207
			todo+=($(cat "$repo/$name.closure"))
		fi
	done | sort -u
}

# The dev packages of SB_DEVDEPS
devdeps_list() {
	local name

	for name in $SB_DEVDEPS; do
		devpkg_resolve "$name" || fail "no development package $name"
	done
}

# A development package from a repository has the package information
# (pkginfo) of the packages of its source that the build of the repository
# selected. If a package of this build depends on another one, it fails the
# check of its dependencies: name the cause.
devpkgs_selection_check() {
	local name src pkg dir needed

	# The runtime dependencies of the packages of this source
	needed=" $(awk '
		FNR == NR { if ($1 == "pkg") own[$2] = 1; next }
		/^Package: / { name = $2 }
		/^Depends: / && (name in own) {
			for (i = 2; i <= NF; i++) {
				dep = $i
				if (dep ~ /^@/)
					continue
				sub(/^\+/, "", dep)
				sub(/.*:/, "", dep)
				print dep
			}
		}
	' "$priv/names" "$SB_TMP_DIR/.packageinfo" | sort -u | tr '\n' ' ')"
	for name in $(closure_list); do
		[ -f "$repo/$name.devdeps" ] || continue
		src="$(sed -n 's/^devpkg://p' "$repo/$name.subdir")"
		dir="$SB_DIR/store/$name-$(read -r hash _ < "$repo/$name.sha256"; echo "$hash")"
		for pkg in $(awk -v src="$src" '
			/^Source-Makefile: / { n = split($2, part, "/"); own = (part[n - 1] == src) }
			own && /^Package: / { print $2 }
		' "$SB_TMP_DIR/.packageinfo"); do
			[[ "$needed" == *" $pkg "* ]] || continue
			grep -qE "^CONFIG_PACKAGE_$pkg=[ym]" "$SB_TOPDIR/.config" || continue
			[ ! -f "$dir/target/pkginfo/$pkg.provides" ] || continue
			log "warning: $name from the repositories has no package information of $pkg, that this SDK selects:" 				"the build of the repositories did not select $pkg. A package that links to it fails," 				"deselect it or add a repository that has $pkg."
		done
	done
}

# 1: "net" for a sandbox with network access, 2: make target
sandbox_exec() {
	local ret=0

	if [ "$backend" = overlay ]; then
		overlay_exec "$@"
		return
	fi
	private_exec "$@" || ret=$?
	if [ -n "$1" ]; then
		private_layer_harvest dl
	else
		private_tree_harvest staging
		private_tree_harvest hostpkg
		private_layer_harvest bin
	fi
	return "$ret"
}

# Copy files as clones where the file system can clone them. GNU cp does it
# on Linux. On macOS the cp of the system does it with clonefile(2), and not
# every version of GNU cp does. A file of the destination can be read-only.
# Arguments: the arguments of cp
clone_copy() {
	if [ "$host_os" = Darwin ]; then
		/bin/cp -c -f "$@"
	else
		cp --reflink=auto --remove-destination "$@"
	fi
}

# Copy a tree into another.
tree_copy() {
	[ -d "$1" ] || return 0
	clone_copy -a "$1/." "$2/"
}

# The root directory of a staging directory holds the runtime files of the
# packages. It is not an input of any build (see interface_hash), and it is
# most of the base, so the private copy leaves it out.
staging_copy() {
	local entry

	for entry in "$1"/* "$1"/.[!.]*; do
		[ -e "$entry" ] || [ -L "$entry" ] || continue
		case "${entry##*/}" in root-*) continue ;; esac
		clone_copy -a "$entry" "$2/"
	done
}

# A build can leave a directory without write permission. The files can be
# links to the files of the private copy, so they keep their permissions.
tree_remove() {
	local dir

	for dir in "$@"; do
		[ -e "$dir" ] || [ -L "$dir" ] || continue
		find "$dir" -type d ! -perm -u+rwx -exec chmod u+rwx {} + 2>/dev/null || true
		rm -rf "$dir"
	done
}

# One line for each path below a directory: path, type, size, time, link.
# 1: directory
manifest() {
	(cd "$1" && find . -mindepth 1 -printf '%p\t%y\t%s\t%T@\t%l\n') | LC_ALL=C sort
}

# The real paths and the paths of the private copies, in pairs.
private_paths() {
	printf '%s\n' \
		"$SB_STAGING_DIR" "$view/staging" \
		"$SB_HOSTPKG_DIR" "$view/hostpkg" \
		"$SB_BUILD_DIR" "$priv/build" \
		"$SB_HOST_BUILD_DIR" "$priv/hostbuild"
}

# Replace the real paths with the private paths ("view") or back ("real")
# in the text files and the symlinks of a tree. The time of a file stays,
# so that make does not see a new file.
# 1: directory, 2: view or real
relocate() {
	local dir="$1" from to file target new i
	local -a paths grep_args=() sed_args=() froms=() tos=()

	mapfile -t paths < <(private_paths)
	for ((i = 0; i < ${#paths[@]}; i += 2)); do
		if [ "$2" = view ]; then
			from="${paths[i]}" to="${paths[i + 1]}"
		else
			from="${paths[i + 1]}" to="${paths[i]}"
		fi
		froms+=("$from")
		tos+=("$to")
		grep_args+=(-e "$from")
		sed_args+=(-e "s|$(printf '%s' "$from" | sed 's/[][\\.*^$|]/\\&/g')|$to|g")
	done

	while IFS= read -r -d '' file; do
		touch -r "$file" "$priv/relocate.time"
		sed -i "${sed_args[@]}" "$file" 2>/dev/null || {
			chmod u+w "${file%/*}"
			sed -i "${sed_args[@]}" "$file"
		} || fail "cannot change the paths in $file"
		touch -r "$priv/relocate.time" "$file"
	done < <(grep -rlIZF --no-messages "${grep_args[@]}" -- "$dir" || true)

	while IFS= read -r -d '' file; do
		target="$(readlink "$file")"
		new="$target"
		for ((i = 0; i < ${#froms[@]}; i++)); do
			new="${new//"${froms[i]}"/"${tos[i]}"}"
		done
		[ "$new" != "$target" ] || continue
		touch -h -r "$file" "$priv/relocate.time"
		ln -sfn "$new" "$file"
		touch -h -r "$priv/relocate.time" "$file"
	done < <(find "$dir" -type l -print0)
	rm -f "$priv/relocate.time"
}

# The private copies of the staging directories hold the base and the dev
# packages, and then the files that the package staged before. They stay
# from one build to the next, as the upper layers of the overlays do, until
# the build dependencies or the host packages of the tree change. The files
# of the host packages of the tree are symlinks.
private_trees_create() {
	local layer

	if [ -d "$view/staging" ] && cmp -s "$priv/deps.key" "$priv/view.key" &&
		[ -z "$(find "$SB_HOSTPKG_DIR" -newer "$priv/view.key" -print -quit)" ]; then
		return 0
	fi
	tree_remove "$view/staging" "$view/hostpkg" "$priv/view.key"
	mkdir -p "$view/staging" "$view/hostpkg"
	staging_copy "$base" "$view/staging"
	staging_copy "$priv/deps/target" "$view/staging"
	tree_copy "$priv/deps/hostpkg" "$view/hostpkg"
	relocate "$view/staging" view
	relocate "$view/hostpkg" view
	cp -r -s -n "$SB_HOSTPKG_DIR/." "$view/hostpkg/"
	for layer in staging hostpkg; do
		manifest "$view/$layer" > "$priv/view.$layer.manifest"
		[ -n "$(ls -A "$priv/$layer" 2>/dev/null)" ] || continue
		tree_remove "$priv/own"
		mkdir -p "$priv/own"
		tree_copy "$priv/$layer" "$priv/own"
		relocate "$priv/own" view
		tree_copy "$priv/own" "$view/$layer"
		tree_remove "$priv/own"
	done
	cp "$priv/deps.key" "$priv/view.key"
}

# The upper layer of a private staging directory: what differs from the
# copy before the first build. A removed file is left out, as find leaves
# out the whiteouts of overlayfs in staging_find.
# 1: staging or hostpkg
private_tree_harvest() {
	local layer="$1" upper="$priv/$1.new"

	[ -f "$priv/view.$layer.manifest" ] || return 0
	manifest "$view/$layer" > "$priv/view.$layer.now"
	tree_remove "$upper"
	mkdir -p "$upper"
	LC_ALL=C comm -13 "$priv/view.$layer.manifest" "$priv/view.$layer.now" | cut -f1 |
		tr '\n' '\0' | (cd "$view/$layer" && cpio -0 -p -d -l -m --quiet "$upper")
	relocate "$upper" real
	tree_remove "$priv/$layer"
	mv "$upper" "$priv/$layer"
	rm -f "$priv/view.$layer.now"
}

# The output directory holds the files that the package wrote before, and
# the download directory holds symlinks to the downloaded files.
# 1: bin or dl
private_layer_create() {
	local layer="$1" file

	tree_remove "$view/$layer"
	mkdir -p "$view/$layer"
	rm -f "$priv/$layer.deleted"
	case "$layer" in
	dl)
		cp -r -s "$dl_dir/." "$view/dl/"
		;;
	bin)
		while read -r file; do
			[ -f "$bin_dir/$file" ] || continue
			mkdir -p "$(dirname "$view/bin/$file")"
			clone_copy -p "$bin_dir/$file" "$view/bin/$file"
		done < <(cat "$priv/bin.exported" 2>/dev/null || true)
		;;
	esac
	manifest "$view/$layer" > "$priv/view.$layer.manifest"
}

# The new and the changed files go to the upper layer, and a list holds the
# removed ones, where overlayfs puts a whiteout.
# 1: bin or dl
private_layer_harvest() {
	local layer="$1" file

	[ -f "$priv/view.$layer.manifest" ] || return 0
	manifest "$view/$layer" > "$priv/view.$layer.now"
	LC_ALL=C comm -13 "$priv/view.$layer.manifest" "$priv/view.$layer.now" |
		awk -F '\t' '$2 != "d" { print $1 }' | while read -r file; do
			mkdir -p "$(dirname "$priv/$layer/$file")"
			mv -f "$view/$layer/$file" "$priv/$layer/$file"
		done
	LC_ALL=C comm -23 \
		<(awk -F '\t' '$2 != "d" { print $1 }' "$priv/view.$layer.manifest") \
		<(cut -f1 "$priv/view.$layer.now") > "$priv/$layer.deleted"
	rm -f "$priv/view.$layer.manifest" "$priv/view.$layer.now"
}

# The build directories of the package are private. Some entries of the
# real directories are inputs of the build, and the private directory has a
# symlink to them: the kernel tree that a kernel module builds against, and
# the package information in the tmp directory. The other entries of the
# real build directory are build directories of packages, also in the
# directory of the kernel tree, for example of the kernel modules.
# 1: private directory, 2: real directory, rest: patterns of the entries
private_links_refresh() {
	local dir="$1" real="$2" pattern entry

	shift 2
	mkdir -p "$dir" "$real"
	find "$dir" -mindepth 1 -maxdepth 1 -type l -lname "$real/*" -delete
	for pattern in "$@"; do
		for entry in "$real"/$pattern; do
			[ -e "$entry" ] || [ -L "$entry" ] || continue
			[ -e "$dir/${entry##*/}" ] || [ -L "$dir/${entry##*/}" ] ||
				ln -s "$entry" "$dir/${entry##*/}"
		done
	done
}

private_prepare() {
	local dir

	mkdir -p "$view" "$priv/deps/target" "$priv/deps/hostpkg" "$SB_HOSTPKG_DIR"
	private_trees_create
	private_layer_create bin
	private_links_refresh "$priv/build" "$SB_BUILD_DIR"
	for dir in "$SB_BUILD_DIR"/linux-*/; do
		[ -d "$dir" ] || continue
		dir="${dir%/}"
		private_links_refresh "$priv/build/${dir##*/}" "$dir" 'linux-*'
	done
	private_links_refresh "$priv/hostbuild" "$SB_HOST_BUILD_DIR"
	# The checks of the downloads write their stamps there
	# (include/download.mk). A stamp names the inode of a file in the
	# download directory, and the build has its own copies of these files.
	[ ! -L "$priv/tmp/dl-verified" ] || rm -f "$priv/tmp/dl-verified"
	mkdir -p "$priv/tmp/dl-verified"
	private_links_refresh "$priv/tmp" "$SB_TMP_DIR" '*' '.[!.]*'
}

# The build sees the private copies through the variables of make. Seatbelt
# on macOS, or bwrap on Linux, lets it write to them only.
# 1: "net" for a sandbox with network access, 2: make target
private_exec() {
	local net="$1" goal="$2" path jobserver real copy
	local -a dirs vars env_args args=() map=()

	private_layer_create dl
	dirs=("$view/staging" "$view/hostpkg" "$view/bin" "$priv/build" "$priv/hostbuild" "$priv/tmp")
	[ -z "$net" ] || dirs+=("$view/dl")
	jobserver="$(echo "$MAKEFLAGS" | sed -n 's/.*--jobserver-auth=fifo:\([^ ]*\).*/\1/p')"
	[ -z "$jobserver" ] || dirs+=("$jobserver")
	if [ -n "$BUILD_TIME_LOG" ]; then
		path="$BUILD_TIME_LOG"
		[ "${path#/}" = "$path" ] && path="$SB_TOPDIR/$path"
		touch "$path"
		dirs+=("$path")
	fi

	vars=(
		STAGING_DIR="$view/staging"
		STAGING_DIR_HOST="$SB_HOST_DIR"
		STAGING_DIR_HOSTPKG="$view/hostpkg"
		BUILD_DIR="$priv/build"
		BUILD_DIR_HOST="$priv/hostbuild"
		TMP_DIR="$priv/tmp"
		OUTPUT_DIR="$view/bin"
		CONFIG_DOWNLOAD_FOLDER="$view/dl"
	)
	# A development package must not hold the paths of the copies
	# (include/package-dev.mk).
	while read -r real && read -r copy; do
		map+=("$copy=$real")
	done < <(private_paths)
	vars+=(DEVPKG_PATH_MAP="${map[*]}")
	env_args=(env TMPDIR="$priv/tmp")
	[ -n "$net" ] || env_args+=(
		npm_config_offline=true
		CARGO_NET_OFFLINE=true
		GOPROXY=off
		PIP_NO_INDEX=1
	)

	if [ "$host_os" = Darwin ]; then
		args=(sandbox-exec -p "$(seatbelt_profile "$net" "${dirs[@]}")")
	else
		root_args_set
		for path in "${dirs[@]}"; do
			args+=(--bind "$path" "$path")
		done
		case "$dl_dir/" in
		"$SB_TOPDIR"/*) ;;
		*) args+=(--ro-bind "$dl_dir" "$dl_dir") ;;
		esac
		for path in "$SB_TOPDIR/key-build" "$SB_TOPDIR/private-key.pem"; do
			[ -e "$path" ] && args+=(--ro-bind /dev/null "$path")
		done
		args+=(--unshare-pid --unshare-ipc --die-with-parent --chdir "$PWD")
		if [ -n "$net" ]; then
			path="$(readlink -f /etc/resolv.conf)"
			[ "${path#/etc/}" = "$path" ] && [ -f "$path" ] && args+=(--ro-bind "$path" "$path")
		else
			args+=(--unshare-net)
		fi
		args=(bwrap "${args[@]}")
	fi

	if [ -z "$net" ]; then
		"${args[@]}" "${env_args[@]}" "${make_cmd[@]}" "${vars[@]}" "$goal"
		return
	fi
	timeout --kill-after=60 "$dl_timeout" "${args[@]}" "${env_args[@]}" "${make_cmd[@]}" "${vars[@]}" "$goal" || {
		local ret=$?

		[ "$ret" != 124 ] || log "the download step did not end in $dl_timeout seconds"
		return "$ret"
	}
}

# 1: "net" for a sandbox with network access, 2: make target
overlay_exec() {
	local net="$1" goal="$2" layer real jobserver args

	root_args_set
	mkdir -p "$priv/deps/target" "$priv/deps/hostpkg" "$SB_HOSTPKG_DIR"
	args+=(
		--overlay-src "$base"
		--overlay-src "$priv/deps/target"
		--overlay "$priv/staging" "$priv/staging.work" "$SB_STAGING_DIR"
		--overlay-src "$SB_HOSTPKG_DIR"
		--overlay-src "$priv/deps/hostpkg"
		--overlay "$priv/hostpkg" "$priv/hostpkg.work" "$SB_HOSTPKG_DIR"
	)

	for layer in build hostbuild tmp bin dl; do
		case "$layer" in
		build) real="$SB_BUILD_DIR" ;;
		hostbuild) real="$SB_HOST_BUILD_DIR" ;;
		tmp) real="$SB_TMP_DIR" ;;
		bin) real="$bin_dir" ;;
		dl) real="$dl_dir" ;;
		esac
		mkdir -p "$real"
		if [ "$layer" = dl ] && [ -z "$net" ]; then
			args+=(--ro-bind "$real" "$real")
			continue
		fi
		args+=(
			--overlay-src "$real"
			--overlay "$priv/$layer" "$priv/$layer.work" "$real"
		)
	done

	for real in "$SB_TOPDIR/key-build" "$SB_TOPDIR/private-key.pem"; do
		[ -e "$real" ] && args+=(--ro-bind /dev/null "$real")
	done

	jobserver="$(echo "$MAKEFLAGS" | sed -n 's/.*--jobserver-auth=fifo:\([^ ]*\).*/\1/p')"
	[ -n "$jobserver" ] && args+=(--bind "$jobserver" "$jobserver")

	if [ -n "$BUILD_TIME_LOG" ]; then
		real="$BUILD_TIME_LOG"
		[ "${real#/}" = "$real" ] && real="$SB_TOPDIR/$real"
		touch "$real"
		args+=(--bind "$real" "$real")
	fi

	args+=(
		--unshare-pid
		--unshare-ipc
		--die-with-parent
		--chdir "$PWD"
	)

	if [ -z "$net" ]; then
		# Package managers wait and retry when the network is down. In
		# offline mode they fail at once.
		bwrap "${args[@]}" --unshare-net \
			--setenv npm_config_offline true \
			--setenv CARGO_NET_OFFLINE true \
			--setenv GOPROXY off \
			--setenv PIP_NO_INDEX 1 \
			"${make_cmd[@]}" "$goal"
		return
	fi

	real="$(readlink -f /etc/resolv.conf)"
	[ "${real#/etc/}" = "$real" ] && [ -f "$real" ] && args+=(--ro-bind "$real" "$real")
	timeout --kill-after=60 "$dl_timeout" bwrap "${args[@]}" "${make_cmd[@]}" "$goal" || {
		local ret=$?

		[ "$ret" != 124 ] || log "the download step did not end in $dl_timeout seconds"
		return "$ret"
	}
}

# The kernel creates the overlay work directory without any permission bit,
# and "rm -rf" of the build directory fails on it.
workdir_fix() {
	local layer

	for layer in $layers; do
		chmod -R u+rwx "$priv/$layer.work" 2>/dev/null || true
	done
}

# The clean targets of a package remove the files that its lists name. A
# build can leave other files in its layers, for example the cache of a
# tool or the files of an earlier build that failed. They are private to
# the package, so drop them all.
layers_clean() {
	local layer

	for layer in staging hostpkg tmp; do
		rm -rf "$priv/$layer" "$priv/$layer.work"
		mkdir -p "$priv/$layer" "$priv/$layer.work"
	done
	tree_remove "$view" "$priv/view.key"
}

# overlayfs marks a removed file with a whiteout, a character device in the
# upper layer. The private sandbox lists the removed files.
# 1: layer, 2: path in the layer
whiteout() {
	[ -c "$priv/$1/$2" ] || grep -qxF -- "$2" "$priv/$1.deleted" 2>/dev/null
}

# The files in the upper layer and the removed files.
# 1: layer
layer_list() {
	(cd "$priv/$1" && find . -mindepth 1 ! -type d)
	cat "$priv/$1.deleted" 2>/dev/null || true
}

# A new file in the download directory must have its sha256 in the files of
# the feed of the package or of the build system. A value that a build
# computes is not a pin: the hash must be in the text that a reviewer reads.
# A file with the hash of another package of the feed is the file that this
# other package expects.
# 1: file in the upper layer of the download directory
dl_pinned() {
	local hash source="$SB_TOPDIR/package" feed

	if ! core_package; then
		feed="${SB_SUBDIR#package/feeds/}"
		source="$(readlink -f "$SB_TOPDIR/feeds/${feed%%/*}")"
	fi
	read -r hash _ < <(sha256sum "$1")
	grep -rqsF --exclude-dir=.git "$hash" "$source" "$SB_TOPDIR/include"
}

# A downloaded file is final: a package cannot replace a file that another
# package or an earlier build put into the download directory.
dl_export() {
	local file

	while read -r file; do
		if [ -f "$priv/dl/$file" ] && [ ! -L "$priv/dl/$file" ] && [ ! -e "$dl_dir/$file" ]; then
			if dl_pinned "$priv/dl/$file"; then
				mkdir -p "$(dirname "$dl_dir/$file")"
				mv "$priv/dl/$file" "$dl_dir/$file"
				echo "$SB_ID: ${file#./}" >> "$SB_DIR/dl-owners.log"
				continue
			fi
			violation "downloaded a file without a hash in its Makefile: dl/${file#./}"
		elif whiteout dl "$file"; then
			violation "removed the downloaded file dl/${file#./}"
		elif ! cmp -s "$priv/dl/$file" "$dl_dir/$file"; then
			violation "changed the downloaded file dl/${file#./}"
		fi
		rm -rf "$priv/dl/$file"
	done < <(layer_list dl)
	rm -f "$priv/dl.deleted"
	[ "$violations" = 0 ] || fail "the download of the package breaks the rules, see $SB_DIR/violations.log"
}

# List the build files in the upper layer of the staging directory. Stamps
# and file lists are private to the package. The install list changes with
# every build and only the image build reads it, so it is not a build file.
# Nor are the input hashes, which only the package index needs.
# Arguments: the find action
staging_find() {
	(
		cd "$priv/staging"
		find . \( -path ./stamp -o -path ./packages -o -path './root-*/stamp' \
			-o -path ./lib/apk -o -path ./etc/apk \
			-o -path './pkginfo/*.install' -o -path './pkginfo/*.install.flags' \
			-o -path './pkginfo/*.input' \
			\) -prune -o \( -type f -o -type l -o -type d \) "$@"
	)
}

staging_tree_create() {
	local tree="$1"

	rm -rf "$tree"
	mkdir -p "$tree/target" "$tree/hostpkg"
	staging_find -print0 | (cd "$priv/staging" && cpio -0 -p -d -l -m --quiet "$tree/target")
	hostpkg_find -print0 | (cd "$priv/hostpkg" && cpio -0 -p -d -l -m --quiet "$tree/hostpkg")
}

# List the host files of the package in the upper layer of the host package
# directory.
# Arguments: the find action
hostpkg_find() {
	(
		cd "$priv/hostpkg"
		find . -path ./stamp -prune -o \( -type f -o -type l -o -type d \) "$@"
	)
}

# The host package directory of the tree holds the host tools of the core
# packages. A package can add host files, but it cannot change a host file
# of the core packages or of a build dependency.
hostpkg_tree_check() {
	local tree="$1" file lower source

	(cd "$tree" && find . ! -type d) > "$priv/tree.list"
	while read -r file; do
		# Python writes the bytecode of a module when it runs it. That of
		# a module of another package is a cache and not a file of this one.
		case "$file" in
		*/__pycache__/*.pyc)
			source="${file##*/}"
			source="${file%/__pycache__/*}/${source%%.*}.py"
			if [ -f "$priv/deps/hostpkg/$source" ] || [ -f "$SB_HOSTPKG_DIR/$source" ]; then
				rm -f "$tree/$file"
				continue
			fi
			;;
		esac
		for lower in "$priv/deps/hostpkg" "$SB_HOSTPKG_DIR"; do
			path_exists "$lower/$file" || continue
			file_same "$tree/$file" "$lower/$file" ||
				violation "changed a host file of another package: ${file#./}"
			rm -f "$tree/$file"
			break
		done
	done < "$priv/tree.list"
}

install_list_export() {
	local own file name

	own="$(basename "$SB_SUBDIR").${SB_VARIANT:-default}.install"
	for file in "$priv"/staging/pkginfo/*.install "$priv"/staging/pkginfo/*.install.flags; do
		[ -f "$file" ] || continue
		name="$(basename "$file")"
		if [ "$name" != "$own" ] && [ "$name" != "$own.flags" ]; then
			violation "install list of another package: pkginfo/$name"
			continue
		fi
		cmp -s "$file" "$SB_STAGING_DIR/pkginfo/$name" && continue
		mkdir -p "$SB_STAGING_DIR/pkginfo"
		cp -p "$file" "$SB_STAGING_DIR/pkginfo/$name"
	done
	[ -f "$priv/staging/pkginfo/$own" ] || rm -f "$SB_STAGING_DIR/pkginfo/$own"
	[ "$violations" = 0 ] || fail "the package breaks the rules, see $SB_DIR/violations.log"
}

# A package can only name its own packages (scripts/devpkg-index.sh).
input_hash_export() {
	local file name

	for file in "$priv"/staging/pkginfo/*.input; do
		[ -f "$file" ] || continue
		name="$(basename "$file" .input)"
		if [ -L "$file" ] || ! apk_name_allowed "$name" ||
			! [[ "$(cat "$file")" =~ ^"$name"\ [^[:space:]]+\ [0-9a-f]{64}$ ]]; then
			violation "wrong input hash: pkginfo/$name.input"
			continue
		fi
		mkdir -p "$SB_STAGING_DIR/pkginfo"
		cp -p "$file" "$SB_STAGING_DIR/pkginfo/$name.input"
	done
	[ "$violations" = 0 ] || fail "the package breaks the rules, see $SB_DIR/violations.log"
}

file_same() {
	if [ -L "$1" ] || [ -L "$2" ]; then
		[ "$(readlink "$1")" = "$(readlink "$2")" ]
		return
	fi
	cmp -s "$1" "$2"
}

path_exists() {
	[ -e "$1" ] || [ -L "$1" ]
}

# 1: path below the staging directory
staging_path_check() {
	local file="${1#./}" name

	case "$file" in
	pkginfo/*.version|pkginfo/*.provides|pkginfo/*.missing|pkginfo/*.license)
		name="${file#pkginfo/}"
		name_allowed info "${name%.*}" ||
			violation "package information of another package: $file"
		;;
	pkginfo/*)
		violation "unknown file in pkginfo: $file"
		;;
	image/*)
		core_package ||
			violation "a feed package cannot write image files: $file"
		;;
	*/*)
		;;
	*.version)
		echo " $core_version_owners " | grep -qF " $SB_SUBDIR " ||
			violation "version file of the base system: $file"
		;;
	esac
}

# A file that a build dependency ships is not a file of this package. The
# package can touch it, but it cannot change it. The files left out are in
# tree.shared for dev_package_take.
staging_tree_check() {
	local tree="$1" file

	: > "$priv/tree.shared"
	(cd "$tree" && find . ! -type d) > "$priv/tree.list"
	while read -r file; do
		staging_path_check "$file"
		path_exists "$priv/deps/target/$file" || continue
		case "$file" in
		./pkginfo/*|./root-*/*) continue ;;
		esac
		if file_same "$tree/$file" "$priv/deps/target/$file"; then
			rm -f "$tree/$file"
			echo "$file" >> "$priv/tree.shared"
			continue
		fi
		variant_owns "./target/${file#./}" ||
			violation "changed a file of a build dependency: ${file#./}"
	done < "$priv/tree.list"
}

dev_package_create() {
	local tree="$1" depends

	depends="$(echo $deps)"
	"$apk" mkpkg \
		--info "name:$dev_name" \
		--info "version:1" \
		--info "arch:noarch" \
		--info "description:build files of $SB_ID" \
		--info "origin:$SB_ID" \
		${depends:+--info "depends:$depends"} \
		--files "$tree" \
		--output "$priv/dev.apk" > "$priv/dev.log" 2>&1 || {
			cat "$priv/dev.log" >&2
			fail "apk failed to create the dev package"
		}
}

# The name of the development package of a target build, as
# include/package-dev.mk names it
devpkg_name() {
	local src="${SB_SUBDIR##*/}"

	case "$target" in host-*) return 1 ;; esac
	if [ -n "$SB_VARIANT" ] && [ "$SB_VARIANT" != __default ]; then
		echo "$src-$SB_VARIANT-dev"
	else
		echo "$src-dev"
	fi
}

# Unpack a development package into the layout of a dev package of the
# sandbox: below target/, with the files for the SDK at their place and the
# paths of the staging directory and the tree in the files.
# 1: package file, 2: package name, 3: destination, 4: staging directory
devpkg_unpack() {
	local file="$1" name="$2" dest="$3" staging="$4"
	local sdk="usr/share/devpkg/sdk/$name" unpacked="$3.unpacked" path

	rm -rf "$dest" "$unpacked"
	mkdir -p "$dest/target" "$unpacked"
	"$apk" extract --allow-untrusted --destination "$unpacked" "$file" \
		> "$priv/deps.log" 2>&1 || {
			cat "$priv/deps.log" >&2
			fail "apk failed to unpack the development package $name"
		}
	tar -C "$unpacked" --exclude=./usr/share/devpkg/sdk --exclude=./usr/share/devpkg/\*.relocate \
		-cf - . | tar -C "$dest/target" -xf -
	[ ! -d "$unpacked/$sdk" ] ||
		tar -C "$unpacked/$sdk" -cf - . | tar -C "$dest/target" -xf -
	[ ! -f "$unpacked/usr/share/devpkg/$name.relocate" ] ||
		while read -r path; do
			case "$path" in
			"$sdk"/*) path="${path#"$sdk"/}" ;;
			usr/share/devpkg/*.relocate) continue ;;
			esac
			path="$dest/target/$path"
			[ -f "$path" ] || continue
			touch -r "$path" "$unpacked.time"
			sed -i -e "s|@OPENWRT_STAGING_DIR@|$staging|g" \
				-e "s|@OPENWRT_TOPDIR@|$SB_TOPDIR|g" "$path"
			touch -r "$unpacked.time" "$path"
		done < "$unpacked/usr/share/devpkg/$name.relocate"
	rm -rf "$unpacked" "$unpacked.time"
	find "$dest/target" -mindepth 1 -depth -type d -empty -delete
}

# The build files of a tree for a comparison: type, mode, and content or
# target. Not the copy of the runtime files in root-*, the image files and
# the version files of the base system (staging_path_check). A development
# package holds an absolute symlink into the staging directory as a relative
# one (include/package-dev.mk), so the comparison takes it as relative.
# 1: tree, 2: staging directory that the tree is
tree_content() {
	local link target

	(
		cd "$1"
		find . \( -path './root-*' -o -path ./image -o -regex '\./[^/]*\.version' \) -prune -o -type f -print0 |
			xargs -0 -r sha256sum | sed 's/^\([0-9a-f]*\)  \(.*\)/\2\tsha256 \1/'
		find . \( -path './root-*' -o -path ./image -o -regex '\./[^/]*\.version' \) -prune -o \
			\( -type f -printf '%p\tmode %m\n' \) -o \
			\( ! -type d ! -type l -printf '%p\ttype %y\n' \)
		find . \( -path './root-*' -o -path ./image -o -regex '\./[^/]*\.version' \) -prune -o \
			-type l -print0 |
		while IFS= read -r -d '' link; do
			target="$(readlink "$link")"
			case "$target" in
			"$2"/*)
				link="${link#./}"
				target="$(realpath -s -m --relative-to="$(dirname "$2/$link")" "$target")"
				link="./$link"
				;;
			esac
			printf '%s\tlink %s\n' "$link" "$target"
		done
	) | LC_ALL=C sort
}

# A build variant can depend on another variant of its source, which stages
# the same files. staging_tree_check left these out of the tree, so leave
# them out of the unpacked development package too.
# 1: unpacked development package
shared_files_drop() {
	local file

	while read -r file; do
		path_exists "$1/$file" || continue
		! file_same "$1/$file" "$priv/deps/target/$file" || rm -f "$1/$file"
	done < "$priv/tree.shared"
}

# The dev package of a target build is its development package <source>-dev,
# that the build put in bin (include/package-dev.mk). It must hold the files
# that the build staged, as its consumers get these files from it: a file
# that a build stages but does not pack is a violation. The copy of the
# runtime files in root-* and the version files of the core packages are only
# for the image build and the package index, which read them from the real
# staging directory. The consumers get the image files too (image_files_pack).
# A host build has no development package, and nothing outside of the
# sandbox knows which files it installed: its dev package is packed here.
# 1: tree
dev_package_take() {
	local tree="$1" name file first='' line path

	rm -f "$priv/dev.devpkg"
	if ! name="$(devpkg_name)"; then
		dev_package_create "$tree"
		return
	fi

	while read -r file; do
		violation "a target build installed a host file: hostpkg/${file#./}"
	done < <(cd "$tree/hostpkg" && find . ! -type d)
	tree_content "$tree/target" "$SB_STAGING_DIR" > "$priv/devpkg.want"
	# A package that the build wrote again with the same content is only
	# in bin, maybe next to older versions.
	for file in $({
		find "$priv/bin" -type f -name "$name-[0-9]*.apk"
		find "$bin_dir" -type f -name "$name-[0-9]*.apk"
	} 2>/dev/null); do
		devpkg_unpack "$file" "$name" "$priv/devpkg.tree" "$SB_STAGING_DIR"
		shared_files_drop "$priv/devpkg.tree/target"
		tree_content "$priv/devpkg.tree/target" "$SB_STAGING_DIR" > "$priv/devpkg.have"
		rm -rf "$priv/devpkg.tree"
		if cmp -s "$priv/devpkg.want" "$priv/devpkg.have"; then
			cp "$file" "$priv/dev.apk"
			echo "$name" > "$priv/dev.devpkg"
			rm -f "$priv/devpkg.want" "$priv/devpkg.have" "$priv/devpkg.first"
			return 0
		fi
		[ -n "$first" ] || { first="$file"; cp "$priv/devpkg.have" "$priv/devpkg.first"; }
	done

	if [ -z "$first" ]; then
		violation "staged build files, but there is no development package $name in bin"
	else
		while read -r line path; do
			if grep -qF "$path	" "$priv/devpkg.want" && grep -qF "$path	" "$priv/devpkg.first"; then
				violation "$name holds another version of the staged file ${path#./}"
			elif [ "$line" = ">" ]; then
				violation "$name holds a file that the build did not stage: ${path#./}"
			else
				violation "staged a file that is not in $name: ${path#./}"
			fi
		done < <({ diff "$priv/devpkg.want" "$priv/devpkg.first" || true; } |
			sed -n 's/^\([<>]\) \([^\t]*\)\t.*/\1 \2/p' | LC_ALL=C sort -u -k2,2)
	fi
	rm -f "$priv/devpkg.want" "$priv/devpkg.have" "$priv/devpkg.first"
}

# The image files are not in the development package, but a boot loader can
# need those of another package: U-Boot packs the bl31.bin of the Arm Trusted
# Firmware. The sandbox keeps them next to the dev package. The dev package of
# a host build holds all files.
# 1: target files of the build
image_files_pack() {
	rm -f "$priv/dev.image"
	[ -f "$priv/dev.devpkg" ] && [ -d "$1/image" ] || return 0
	tar -C "$1" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner \
		-cf "$priv/dev.image" image ||
		fail "cannot pack the image files"
}

# The list of the files of the dev package and its interface hash
# 1: tree
dev_files_list() {
	local tree="$1"

	(
		cd "$tree"
		find . -type f -print0 | xargs -0 -r sha256sum | sed 's/  / /'
		find . -type l -printf 'link:%l %p\n'
	) > "$priv/dev.files"
	interface_hash "$tree" > "$priv/dev.ifhash"
}

# 1: shared library, 2: prefix of the binutils for it
library_interface() {
	"$SB_TOPDIR/scripts/library-interface.sh" "$1" "$2"
}

# A consumer builds again when this hash of one of its build dependencies
# changes. The hash covers what a build can take from the dev package:
# every file by content, but a shared library by its name and its exported
# symbols, because a consumer links to these and not to the code. A static
# library next to its shared library is left out for the same reason. The
# copy of the runtime files in the root directory is not an input of any
# build.
interface_hash() {
	local tree="$1" hash file cross

	while read -r hash file; do
		case "$file" in
		./target/root-*/*) continue ;;
		./target/*) cross="$SB_CROSS" ;;
		*) cross= ;;
		esac
		case "$file" in
		*.so|*.so.*)
			[ "${hash#link:}" != "$hash" ] ||
				hash="lib:$(library_interface "$tree/$file" "$cross" | sha256sum)" ||
				hash="$(sha256sum < "$tree/$file")"
			;;
		*.a)
			# The linker takes the shared library if both exist.
			path_exists "$tree/${file%.a}.so" && continue
			;;
		esac
		echo "$hash $file"
	done < "$priv/dev.files" | LC_ALL=C sort | sha256sum
}

# Trusted steps outside of the sandbox read the build files of the packages
# from the real staging directory, for example the image build. A package
# cannot replace a file of another package there. The root directory is the
# exception, because packages that conflict at run time ship the same paths:
# a core package replaces the file, and the file of a feed package stays out.
staging_real_check() {
	local tree="$1" file name

	LC_ALL=C comm -13 "$priv/export.list" "$priv/export.list.new" > "$priv/export.added"
	: > "$priv/export.shared"
	while read -r file; do
		path_exists "$SB_STAGING_DIR/$file" || continue
		if file_same "$tree/$file" "$SB_STAGING_DIR/$file"; then
			echo "$file" >> "$priv/export.shared"
			continue
		fi
		variant_owns "./target/${file#./}" && continue
		case "$file" in
		./root-*/*)
			core_package && continue
			echo "$file" >> "$priv/export.shared"
			echo "$SB_ID: ${file#./}" >> "$SB_DIR/root-conflicts.log"
			;;
		./pkginfo/*)
			name="${file#./pkginfo/}"
			if ! name_allowed pkg "${name%.*}"; then
				echo "$file" >> "$priv/export.shared"
			elif ! alternative_keeps "$file"; then
				violation "another package wrote the package information: ${file#./}"
			fi
			;;
		*)
			alternative_keeps "$file" ||
				violation "file of another package in the staging directory: ${file#./}"
			;;
		esac
	done < "$priv/export.added"
}

# A file of an alternative package stays in the real staging directory, and
# the file of this package stays out of it.
# 1: path below the staging directory
alternative_keeps() {
	local file="$1" owner

	owner="$(staging_owner "$file")"
	[ -n "$owner" ] && sources_conflict "$(cat "$repo/$owner.subdir")" || return 1
	echo "$file" >> "$priv/export.shared"
	echo "$SB_ID: ${file#./} ($owner)" >> "$SB_DIR/staging-conflicts.log"
}

# The dev package that ships a path of the real staging directory.
# 1: path below the staging directory
staging_owner() {
	local file

	file="$(path="./target/${1#./}" awk '
		substr($0, index($0, " ") + 1) == ENVIRON["path"] { print FILENAME; exit }
	' "$repo"/*.files)"
	[ -z "$file" ] || basename "$file" .files
}

# The names that the packages of a source package take, and the names that
# they conflict with. Line format: "name <name>" or "conflict <name>".
# 1: subdir of the source package
source_names() {
	local makefile

	makefile="$(readlink -f "$SB_TOPDIR/$1")/Makefile"
	awk -v subdir="$1/Makefile" -v real="${makefile#"$(readlink -f "$SB_TOPDIR")"/}" '
		/^Source-Makefile: / { own = ($2 == subdir || $2 == real) }
		!own { next }
		/^Package: / { print "name " $2 }
		/^Provides: / { for (i = 2; i <= NF; i++) { sub(/^@/, "", $i); print "name " $i } }
		/^Conflicts: / { for (i = 2; i <= NF; i++) print "conflict " $i }
	' "$SB_TMP_DIR/.packageinfo" | sort -u
}

# Packages that declare a conflict with each other are alternatives, for
# example luajit and luajit2. They ship the same build files, and a consumer
# gets the files of the one that it depends on, from its dev package. In the
# real staging directory the files of the first one stay.
# 1: subdir of the other source package
sources_conflict() {
	local own other

	own="$(source_names "$SB_SUBDIR")"
	other="$(source_names "$1")"
	{
		sed -n 's/^conflict //p' <<< "$own"
		sed -n 's/^name //p' <<< "$other"
	} | sort | uniq -d | grep -q . && return 0
	{
		sed -n 's/^conflict //p' <<< "$other"
		sed -n 's/^name //p' <<< "$own"
	} | sort | uniq -d | grep -q .
}

# Another package can ship the same file with the same content. That package
# owns the file in the real staging directory: this package does not copy it
# and does not remove it later.
staging_real_update() {
	local tree="$1" file

	while read -r file; do
		rm -f "$tree/$file"
	done < "$priv/export.shared"
	LC_ALL=C comm -23 "$priv/export.list.new" "$priv/export.shared" > "$priv/export.list.own"

	LC_ALL=C comm -23 "$priv/export.list" "$priv/export.list.own" |
		while read -r file; do
			rm -f "$SB_STAGING_DIR/$file"
		done
	# A package can install a file without write permission, for example a
	# header. cp cannot write into such a file, so it must replace the file.
	cp -a --remove-destination "$tree/." "$SB_STAGING_DIR/" ||
		fail "cannot copy the build files to $SB_STAGING_DIR"
	mv "$priv/export.list.own" "$priv/export.list"
	rm -f "$priv/export.list.new"
}

# Remove the unpacked files of the older versions of the dev package. The
# sandboxes that use them keep their hard links.
store_clean() {
	local dir

	for dir in "$SB_DIR/store/$dev_name"-*; do
		[[ "${dir##*/}" =~ ^"$dev_name"-[0-9a-f]{64}$ ]] || continue
		rm -rf "$dir"
	done
}

staging_export() {
	local tree="$priv/dev.tree" key name

	key="$({
		staging_find \( -type d -printf '%P/\n' -o -printf '%P %y %s %T@ %l\n' \)
		hostpkg_find \( -type d -printf 'host %P/\n' -o -printf 'host %P %y %s %T@ %l\n' \)
	} | LC_ALL=C sort | sha256sum)"
	[ -f "$repo/$dev_name.apk" ] &&
		[ "$key $deps" = "$(cat "$priv/staging.key" 2>/dev/null)" ] && return 0

	staging_tree_create "$tree"
	staging_tree_check "$tree/target"
	hostpkg_tree_check "$tree/hostpkg"
	(cd "$tree/target" && find . ! -type d | LC_ALL=C sort) > "$priv/export.list.new"
	touch "$priv/export.list"

	[ "$violations" = 0 ] || fail "the build files of the package break the rules, see $SB_DIR/violations.log"
	# After a clean, the package has no build files and no dev package.
	if [ -n "$(ls -A "$tree/target")$(ls -A "$tree/hostpkg")" ]; then
		dev_package_take "$tree"
		[ "$violations" = 0 ] || fail "the dev package does not hold the build files, see $SB_DIR/violations.log"
		image_files_pack "$tree/target"
		dev_files_list "$tree"
		{
			cat "$priv/dev.apk"
			[ ! -f "$priv/dev.image" ] || cat "$priv/dev.image"
		} | sha256sum > "$priv/dev.sha256"
	fi

	lock_take
	staging_real_check "$tree/target"
	[ "$violations" = 0 ] || fail "the build files of the package break the rules, see $SB_DIR/violations.log"
	staging_real_update "$tree/target"
	closure_list > "$priv/dev.closure"
	echo "$SB_SUBDIR" > "$repo/$dev_name.subdir"
	if [ ! -f "$priv/dev.apk" ]; then
		rm -f "$repo/$dev_name".{apk,image,files,closure,ifhash,sha256,devpkg} "$priv/dev.closure"
		store_clean
		lock_release
		rm -rf "$tree"
		echo "$key $deps" > "$priv/staging.key"
		return 0
	fi
	mv "$priv/dev.files" "$repo/$dev_name.files"
	mv "$priv/dev.closure" "$repo/$dev_name.closure"
	mv "$priv/dev.ifhash" "$repo/$dev_name.ifhash"
	mv "$priv/dev.sha256" "$repo/$dev_name.sha256"
	if [ -f "$priv/dev.devpkg" ]; then
		# The name of the development package of a build variant is not
		# that of its dev package (devpkgs_fetch).
		name="$(cat "$priv/dev.devpkg")"
		[ "$name" = "$dev_name" ] || echo "$dev_name" > "$repo/$name.provider"
		mv "$priv/dev.devpkg" "$repo/$dev_name.devpkg"
	else
		rm -f "$repo/$dev_name.devpkg"
	fi
	if [ -f "$priv/dev.image" ]; then
		mv "$priv/dev.image" "$repo/$dev_name.image"
	else
		rm -f "$repo/$dev_name.image"
	fi
	mv "$priv/dev.apk" "$repo/$dev_name.apk"
	store_clean
	lock_release

	rm -rf "$tree"
	echo "$key $deps" > "$priv/staging.key"
}

apk_name() {
	{ "$apk" adbdump "$1" < /dev/null 2>/dev/null || true; } | sed -n 's/^  name: //p' | head -1
}

core_package() {
	[ "${SB_SUBDIR#package/feeds/}" = "$SB_SUBDIR" ]
}

# A boot loader package of the core tree writes image files to the output
# directory of the target. It owns a file that it created.
bin_image_allowed() {
	local file="$1"

	core_package || return 1
	case "$file" in
	./targets/*/packages/*) return 1 ;;
	./targets/*) ;;
	*) return 1 ;;
	esac
	path_exists "$bin_dir/$file" || return 0
	grep -qxF "$file" "$priv/bin.owned"
}

bin_check() {
	local file name

	touch "$priv/bin.owned"
	while read -r file; do
		if whiteout bin "$file"; then
			[ -f "$bin_dir/$file" ] || continue
			grep -qxF "$file" "$priv/bin.owned" && continue
			name="$(apk_name "$bin_dir/$file")"
			apk_name_allowed "$name" ||
				violation "removed a file of another package: bin/${file#./}"
			continue
		fi
		case "$file" in
		*.apk)
			name="$(apk_name "$priv/bin/$file")"
			apk_name_allowed "$name" ||
				violation "binary package with the name of another package: $name (bin/${file#./})"
			case "$(basename "$file")" in
			"$name"-[0-9]*.apk) ;;
			*) violation "binary package $name has the file name bin/${file#./}" ;;
			esac
			;;
		*)
			bin_image_allowed "$file" ||
				violation "wrote a file that is not a package: bin/${file#./}"
			;;
		esac
	done < "$priv/bin.list"
}

# The binary packages of one source package depend on each other in make,
# in the order in which the build created them. Keep the time of the file,
# or the next build creates the packages again.
apk_sign() {
	[ -n "$SB_SIGN_KEY" ] || return 0
	touch -r "$1" "$priv/bin.stamp"
	"$apk" adbsign --allow-untrusted --sign-key "$SB_SIGN_KEY" "$1" ||
		fail "apk failed to sign $1"
	touch -r "$priv/bin.stamp" "$1"
}

bin_export() {
	local file real

	layer_list bin > "$priv/bin.list"
	bin_check
	if [ "$violations" != 0 ]; then
		while read -r file; do
			rm -rf "$priv/bin/$file"
		done < "$priv/bin.list"
		fail "the output of the package breaks the rules, see $SB_DIR/violations.log"
	fi

	while read -r file; do
		real="$bin_dir/$file"
		if whiteout bin "$file"; then
			rm -f "$real" "$priv/bin/$file"
			echo "$file" >> "$priv/bin.removed"
			continue
		fi
		echo "$file" >> "$priv/bin.exported"
		case "$file" in
		*.apk)
			apk_sign "$priv/bin/$file"
			;;
		*)
			grep -qxF "$file" "$priv/bin.owned" || echo "$file" >> "$priv/bin.owned"
			;;
		esac
		mkdir -p "$(dirname "$real")"
		mv -f "$priv/bin/$file" "$real"
	done < "$priv/bin.list"
	rm -f "$priv/bin.deleted"

	# The private sandbox gives the next build a copy of these files.
	touch "$priv/bin.exported" "$priv/bin.removed"
	LC_ALL=C sort -u "$priv/bin.exported" |
		{ grep -vxFf "$priv/bin.removed" || true; } > "$priv/bin.exported.new"
	mv "$priv/bin.exported.new" "$priv/bin.exported"
	rm -f "$priv/bin.removed"
}

# The layers of the two backends do not mix. A symlink of a private build
# directory points to a real path, and in an upper layer of the overlay it
# covers that path. Drop the layers and the private copies, and keep the
# lists of the files that the package exported.
backend_switch() {
	local layer old

	old="$(cat "$priv/backend" 2>/dev/null)" ||
		if [ -d "$view" ]; then old=private; else old=overlay; fi
	[ "$old" != "$backend" ] || return 0
	for layer in $layers; do
		tree_remove "$priv/$layer" "$priv/$layer.work"
	done
	tree_remove "$view" "$priv/staging.key" "$priv/deps.key" "$priv"/view.*
}

mkdir -p "$repo" "$priv/deps"
backend_switch
echo "$backend" > "$priv/backend"
for layer in $layers; do
	mkdir -p "$priv/$layer" "$priv/$layer.work"
done

base_create
names_list
goal="${target#host-}"
# The download step needs the build dependencies too: a vendor download
# method runs the Go command of the host compiler package.
devpkgs_fetch
deps="$({ deps_available; devdeps_list; } | sort -u)"
[ -z "$SB_DEVDEPS" ] || devpkgs_selection_check
deps_populate
[ "$backend" = overlay ] || private_prepare
time_log setup

# Only the download step has network access. It runs before the build step,
# which has none.
ret=0
case "$goal" in
download|prepare|configure|compile)
	sandbox_exec net download || ret=$?
	workdir_fix
	dl_export
	time_log download
	;;
esac
[ "$ret" = 0 ] || exit "$ret"
[ "$goal" = download ] && exit 0

sandbox_exec "" "$target" || ret=$?
workdir_fix
time_log build
[ "$ret" = 0 ] || exit "$ret"
case "$goal" in
clean|clean-build) layers_clean ;;
esac

install_list_export
staging_export
time_log staging
bin_export
input_hash_export
time_log bin
