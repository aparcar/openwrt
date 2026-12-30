# SPDX-License-Identifier: GPL-2.0-only
#
# elfutils for macOS, which nixpkgs builds for Linux only. The patches and
# gnulib make up for what the C library lacks.
{ tool, src, nativeBuildInputs, zlib }:
let
  modules = [ "argp" "fallocate-posix" "fnmatch-gnu" "fts" "obstack-printf-posix" "progname" "strchrnul" "tsearch" ];
  # objects of gnulib that the libraries need as well
  objects = [
    "exitfail" "posix_fallocate" "mbszero" "obstack" "obstack_printf" "printf-args" "printf-frexp"
    "printf-frexpl" "printf-parse" "tsearch" "vasnprintf" "xsize"
  ];
in
tool "elfutils" {
  inherit src nativeBuildInputs;
  buildInputs = [ zlib ];
  preConfigure = ''
    gnulib-tool --source-base=libgnu --libtool --avoid=reallocarray --import ${toString modules}
    AUTOPOINT=true autoreconf -fi
    export CPPFLAGS="-I$PWD/lib" CFLAGS="-O2 -Wno-error -fPIC -std=gnu17"
    export ac_cv_search_argp_parse=yes ac_cv_search_fts_close=yes ac_cv_search__obstack_free=yes ac_cv_buildid=yes
  '';
  configureFlags = [
    "--enable-maintainer-mode"
    "--without-libintl-prefix"
    "--without-libiconv-prefix"
    "--disable-debuginfod"
    "--disable-libdebuginfod"
    "--disable-nls"
    "--disable-shared"
    "--enable-static"
    "--without-lzma"
    "--without-bzlib"
    "--without-zstd"
    "--disable-symbol-versioning"
    "--disable-dependency-tracking"
  ];
  buildPhase = ''
    runHook preBuild
    export libgnu=$PWD/libgnu/.libs/libgnu.a
    flags=(
      -j$NIX_BUILD_CORES
      am__CONFIG_DISTCLEAN_FILES=
      'DEFAULT_INCLUDES=$(if $(findstring src,$(subdir)),,-I.) -I$(top_builddir) -I$(top_srcdir)/libgnu'
      'AM_LDFLAGS=$(STACK_USAGE_NO_ERROR)'
      'LIBS+=$(if $(findstring src,$(subdir)), $(libgnu))'
      ${toString (map (o: "'LIBS+=$(wildcard $(top_builddir)/libgnu/libgnu_la-${o}.o)'") objects)}
      REPLACE_FCNTL=0 REPLACE_FREE=0 REPLACE_FSTAT=0 REPLACE_OPEN=0
      REPLACE_OBSTACK=0 REPLACE_OBSTACK_PRINTF=0
      'bin_PROGRAMS=elflint findtextrel elfcmp unstrip stack elfcompress elfclassify srcfiles' EXEEXT=
    )
    # the release comes with generated files of its own
    make "''${flags[@]}" maintainer-clean || true
    make "''${flags[@]}" 'SUBDIRS=$(wildcard libgnu)'
    # make passes this on to the subdirectories, where nothing matches
    subdirs='SUBDIRS=$(wildcard config lib libelf libcpu backends libebl libdwelf libdwfl libdwfl_stacktrace libdw src)'
    make "''${flags[@]}" "$subdirs"
    runHook postBuild
  '';
  installPhase = ''make "''${flags[@]}" "$subdirs" install'';
}
