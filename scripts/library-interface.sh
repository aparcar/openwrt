#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Copyright (C) 2026 John Crispin <john@phrozen.org>
#
# Print the interface of a shared library: its SONAME and its dynamic
# symbols. A program that links against the library depends on these only.
# The size of a data symbol is part of the interface, because a program can
# hold a copy of the object. The size of a function is not.
# Fails if the file is no shared library, for example a linker script.
#
# Usage: library-interface.sh <shared library> [<prefix of the binutils>]

"${2}readelf" -d "$1" 2>/dev/null | grep -F '(SONAME)' || exit 1
"${2}nm" -D -S --defined-only --with-symbol-versions "$1" 2>/dev/null |
	awk '{
		type = $(NF - 1)
		print type, $NF, (NF == 4 && type !~ /^[TtWwiI]$/ ? $2 : "")
	}' | LC_ALL=C sort
