# SPDX-License-Identifier: GPL-2.0-only
#
# Builds toolchain/ with OpenWrt's own Makefiles, inside the Nix sandbox. The
# output holds the toolchain directory of staging_dir plus the empty stamp
# files of build_dir, so make checks the stamps itself and builds whatever the
# output does not cover. The host tools are in tools.nix.
{ pkgs, lib }:
let
  fs = lib.fileset;
  root = ../.;

  hostTools = import ./tools.nix { inherit pkgs lib; };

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
        # rules.mk calls gtrue and gfalse on macOS
        ++ lib.optional stdenv.hostPlatform.isDarwin coreutils-prefixed
        # nixpkgs also puts the compiler itself, which can not link programs, in
        # PATH as aarch64-unknown-linux-gnu-gcc. config.guess gives the same name
        # on ARM, so configure of GCC takes it. The one for x86_64 has "pc".
        ++ lib.optional (stdenv.hostPlatform.isLinux && stdenv.hostPlatform.isAarch64) (
          runCommand "openwrt-cc-names" { } ''
            mkdir -p $out/bin
            for tool in gcc g++ c++ cpp; do
              ln -s ${stdenv.cc}/bin/$tool $out/bin/${stdenv.hostPlatform.config}-$tool
            done
          ''
        )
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

  # Every source of toolchain/, written by nix/update-sources.sh.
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
    ../tools/Makefile
    ../tools/include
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

  # Runs make in a root with /usr/bin/env, which rules.mk uses as SHELL. The
  # sandbox has none, and patching the scripts would change the hashes that
  # the stamps are named after.
  owrtBuild =
    {
      name,
      board,
      subtarget,
      files,
      goal,
      extraConfig ? "",
    }:
    pkgs.stdenvNoCC.mkDerivation {
      inherit name goal;
      src = fs.toSource {
        inherit root;
        fileset = fs.unions (common ++ files);
      };
      nativeBuildInputs = prerequisites ++ [ pkgs.stdenv.cc pkgs.bubblewrap ];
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
      '';
      buildPhase = ''
        export HOME=$NIX_BUILD_TOP
        export OPENWRT_HOST_TOOLS=${hostTools}
        mkdir -p feeds package
        touch feeds.conf
        # prereq descends into image, which is not an input on purpose
        mkdir -p target/linux/${board}/image
        printf '%%:\n\t@:\n' > target/linux/${board}/image/Makefile
        bwrap --dev-bind /dev /dev --proc /proc --ro-bind /nix /nix --ro-bind /etc /etc \
          --bind $NIX_BUILD_TOP $NIX_BUILD_TOP --tmpfs /tmp \
          --ro-bind ${pkgs.bash}/bin/sh /bin/sh \
          --ro-bind ${pkgs.coreutils}/bin/env /usr/bin/env \
          --chdir $PWD \
          bash -c 'make defconfig && make $goal V=s -j$NIX_BUILD_CORES'
      '';
      installPhase = ''
        mkdir -p $out/staging_dir $out/build_dir
        cp .config $out/config
        cp -a staging_dir/toolchain-* $out/staging_dir/
        rm -f $out/staging_dir/*/stamp/.t*_compile*
        # links into the build tree, which prereq makes again
        find $out -lname "$PWD/*" -delete
        (cd build_dir; find . -maxdepth 4 -type f -empty \
          '(' -name '.prepared*' -o -name '.configured*' -o -name '.built*' ')' -print0 | \
          tar --null -T - -cf - ) | tar -C $out/build_dir -xf -
      '';
    };

  mkToolchain =
    { board, subtarget, extraConfig ? "" }:
    owrtBuild {
      name = "openwrt-toolchain-${board}-${subtarget}";
      inherit board subtarget extraConfig;
      files = [ ../toolchain (targetFiles board) ];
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
  inherit prerequisites ltoBinutils hostTools mkToolchain;
  # The toolchain needs bubblewrap, so on macOS make builds it.
  packages = { tools = hostTools; } // lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux (
    lib.listToAttrs (
      map (t: lib.nameValuePair "toolchain-${t.board}-${t.subtarget}" (mkToolchain t)) targets
    )
  );
}
