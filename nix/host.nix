# SPDX-License-Identifier: GPL-2.0-only
#
# Builds tools/ and toolchain/ with OpenWrt's own Makefiles, inside the Nix
# sandbox. The output holds staging_dir plus the empty stamp files of
# build_dir, the layout that scripts/ext-tools.sh restores as well, so make
# checks the stamps itself and builds whatever the output does not cover.
{ pkgs, lib }:
let
  fs = lib.fileset;
  root = ../.;

  # Only the programs. As regular inputs these packages would also put the
  # headers and libraries they come with, such as OpenSSL and zlib, in the way
  # of the ones OpenWrt builds. ncurses is the one library OpenWrt asks for.
  prerequisites = [
    (pkgs.buildEnv {
      name = "openwrt-prerequisites";
      pathsToLink = [ "/bin" ];
      ignoreCollisions = true;
      paths = map lib.getBin (
        with pkgs; [
          bash bzip2 coreutils curl diffutils file findutils gawk getopt git
          gnugrep gnumake gnused gnutar gzip patch perl pkg-config python3
          rsync unzip util-linux wget which xz
        ]
      );
    })
    pkgs.ncurses
  ];

  # Common distributions let ar, nm and ranlib find the LTO plugin of the host
  # compiler, nixpkgs does not. The static libraries of host packages that use
  # LTO, such as apk, have no symbol index without it.
  ltoBinutils = pkgs.runCommand "openwrt-lto-binutils" { } ''
    mkdir -p $out/bin
    plugin=$(echo ${pkgs.stdenv.cc.cc}/libexec/gcc/*/*/liblto_plugin.so)
    [ -f "$plugin" ]
    for tool in ar nm ranlib; do
      printf '#!%s\nexec %s --plugin %s "$@"\n' ${pkgs.runtimeShell} \
        ${pkgs.stdenv.cc.bintools.bintools}/bin/$tool "$plugin" > $out/bin/$tool
    done
    chmod +x $out/bin/*
  '';

  # Every source of tools/ and toolchain/, written by nix/update-sources.sh.
  dl = pkgs.linkFarm "openwrt-dl" (
    lib.mapAttrs (
      file: sha256:
      pkgs.fetchurl {
        name = lib.strings.sanitizeDerivationName file;
        urls = map (m: "${m}/${file}") [
          "https://sources.cdn.openwrt.org"
          "https://sources.openwrt.org"
        ];
        inherit sha256;
      }
    ) (lib.importJSON ./sources.json)
  );

  common = [
    ../Config.in
    ../Makefile
    ../config
    ../include
    ../rules.mk
    ../scripts
    ../tools
    ../package/Makefile
    ../toolchain/info.mk
    ../target/Config.in
    ../target/Makefile
    ../target/linux/Makefile
    (fs.fileFilter (f: f.name == "Config.in") ../target/imagebuilder)
    (fs.fileFilter (f: f.name == "Config.in") ../target/sdk)
    (fs.fileFilter (f: f.name == "Config.in") ../target/toolchain)
    (fs.fileFilter (f: lib.hasPrefix "Config" f.name || f.name == "Makefile") ../toolchain)
  ];

  # The kernel headers take the version, patches and files of the target, but
  # images, device trees and the base files do not reach the toolchain.
  targetFiles =
    board:
    fs.difference (fs.unions [
      ../target/linux/generic
      (root + "/target/linux/${board}")
    ]) (
      fs.unions (
        map fs.maybeMissing [
          ../target/linux/generic/image
          ../target/linux/generic/other-files
          (root + "/target/linux/${board}/image")
          (root + "/target/linux/${board}/base-files")
          (root + "/target/linux/${board}/dts")
        ]
      )
    );

  # The target scan needs the name, the features and the kernel version.
  targetMeta = board: [
    (root + "/target/linux/${board}/Makefile")
    (fs.fileFilter (f: f.name == "target.mk") (root + "/target/linux/${board}"))
    (fs.fileFilter (f: lib.hasPrefix "kernel-" f.name) ../target/linux/generic)
  ];

  # The prebuilt Rust toolchain asks for the loader of a common distribution.
  foreignLoader = "/lib64/ld-linux-x86-64.so.2";
  foreignLibs = lib.makeLibraryPath [ pkgs.stdenv.cc.cc.lib pkgs.zlib ];

  # Runs make in a root with /usr/bin/env, which rules.mk uses as SHELL. The
  # sandbox has none, and patching the scripts would change the hashes that
  # the stamps of tools/ are named after.
  owrtBuild =
    {
      name,
      board,
      subtarget,
      files,
      base ? null,
      goal,
      extraConfig ? "",
    }:
    pkgs.stdenvNoCC.mkDerivation {
      inherit name goal;
      src = fs.toSource {
        inherit root;
        fileset = fs.unions (common ++ files);
      };
      nativeBuildInputs = prerequisites ++ [ pkgs.stdenv.cc pkgs.bubblewrap pkgs.patchelf ];
      hardeningDisable = [ "all" ];
      dontConfigure = true;
      dontFixup = true;
      enableParallelBuilding = true;
      config = ''
        CONFIG_TARGET_${board}=y
        CONFIG_TARGET_${board}_${subtarget}=y
        CONFIG_DEVEL=y
        CONFIG_AUTOREMOVE=y
        ${extraConfig}
      '';
      unpackPhase = ''
        cp -r $src openwrt
        chmod -R u+w openwrt
        cd openwrt
        ln -s ${dl} dl
        echo nix > version
        echo 1 > version.date
        printf '%s' "$config" > .config
        ${lib.optionalString (base != null) "bash ${./install.sh} ${base} ."}
      '';
      buildPhase = ''
        export HOME=$NIX_BUILD_TOP
        # cmake looks for iconv.h in /usr/include only
        export CMAKE_INCLUDE_PATH=${lib.getDev pkgs.stdenv.cc.libc}/include
        mkdir -p feeds package
        touch feeds.conf
        # prereq descends into image, which is not an input on purpose
        mkdir -p target/linux/${board}/image
        printf '%%:\n\t@:\n' > target/linux/${board}/image/Makefile
        bwrap --dev-bind /dev /dev --proc /proc --ro-bind /nix /nix --ro-bind /etc /etc \
          --bind $NIX_BUILD_TOP $NIX_BUILD_TOP --tmpfs /tmp \
          --ro-bind ${pkgs.bash}/bin/sh /bin/sh \
          --ro-bind ${pkgs.coreutils}/bin/env /usr/bin/env \
          --ro-bind ${pkgs.nix-ld}/libexec/nix-ld ${foreignLoader} \
          --setenv NIX_LD ${pkgs.stdenv.cc.bintools.dynamicLinker} \
          --setenv NIX_LD_LIBRARY_PATH ${foreignLibs} \
          --chdir $PWD \
          bash -c 'make defconfig && make $goal -j$NIX_BUILD_CORES'
      '';
      installPhase = ''
        mkdir -p $out/staging_dir $out/build_dir
        cp .config $out/config
        cp -a staging_dir/host $out/staging_dir/
        for d in staging_dir/toolchain-*; do [ ! -d $d ] || cp -a $d $out/staging_dir/; done
        rm -f $out/staging_dir/host/.prereq-build $out/staging_dir/*/stamp/.t*_compile*
        # let the Rust toolchain run where the usual loader does not exist
        if [ -f staging_dir/host/stamp/.rust_files ]; then
          (cd $out/staging_dir/host; while read -r f; do
            needed="$(patchelf --print-needed "$f" 2>/dev/null)" || continue
            [ "$(patchelf --print-interpreter "$f" 2>/dev/null)" != ${foreignLoader} ] || \
              patchelf --set-interpreter ${pkgs.stdenv.cc.bintools.dynamicLinker} "$f"
            ! grep -qE '^lib(gcc_s|z|stdc\+\+)\.so' <<<"$needed" || \
              patchelf --add-rpath ${foreignLibs} "$f"
          done < stamp/.rust_files)
        fi
        # links into the build tree, which prereq makes again
        find $out -lname "$PWD/*" -delete
        (cd build_dir; find . -maxdepth 4 -type f -empty \
          '(' -name '.prepared*' -o -name '.configured*' -o -name '.built*' ')' -print0 | \
          tar --null -T - -cf - ) | tar -C $out/build_dir -xf -
      '';
    };

  mkTools =
    { board, subtarget, extraConfig ? "" }:
    owrtBuild {
      name = "openwrt-tools-${board}-${subtarget}";
      inherit board subtarget extraConfig;
      files = targetMeta board;
      goal = "tools/compile";
    };

  mkToolchain =
    { board, subtarget, extraConfig ? "" }@args:
    owrtBuild {
      name = "openwrt-toolchain-${board}-${subtarget}";
      inherit board subtarget extraConfig;
      files = [ ../toolchain (targetFiles board) ];
      base = mkTools args;
      goal = "toolchain/compile";
    };

  dirs = path: lib.attrNames (lib.filterAttrs (_: t: t == "directory") (builtins.readDir path));
  targets = lib.concatMap (
    board:
    map (subtarget: { inherit board subtarget; }) (
      let
        subs = lib.filter (s: builtins.pathExists (root + "/target/linux/${board}/${s}/target.mk")) (
          dirs (root + "/target/linux/${board}")
        );
      in
      if subs == [ ] then [ "generic" ] else subs
    )
  ) (lib.remove "generic" (dirs ../target/linux));
in
{
  inherit prerequisites ltoBinutils mkTools mkToolchain;
  packages = lib.listToAttrs (
    lib.concatMap (t: [
      (lib.nameValuePair "tools-${t.board}-${t.subtarget}" (mkTools t))
      (lib.nameValuePair "toolchain-${t.board}-${t.subtarget}" (mkToolchain t))
    ]) targets
  );
}
