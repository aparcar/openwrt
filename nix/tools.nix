# SPDX-License-Identifier: GPL-2.0-only
#
# The content of staging_dir/host: host tools from nixpkgs, and the ones that
# nixpkgs lacks or that OpenWrt patches. tools/Makefile links it into the
# buildroot, tools/<name>/patches holds the patches.
{ pkgs, lib }:
let
  inherit (pkgs) stdenv;
  inherit (stdenv.hostPlatform) isDarwin isLinux;
  static = pkgs.stdenvAdapters.makeStaticLibraries stdenv;

  fetchFrom =
    mirrors: file: sha256:
    pkgs.fetchurl {
      name = lib.strings.sanitizeDerivationName file;
      urls = map (m: "${m}/${file}") mirrors;
      inherit sha256;
    };
  mirrors = [
    "https://sources.cdn.openwrt.org"
    "https://sources.openwrt.org"
  ];
  fetch = fetchFrom mirrors;

  patchesOf =
    name:
    let
      dir = ../tools + "/${name}/patches";
    in
    map (f: dir + "/${f}") (lib.naturalSort (lib.attrNames (builtins.readDir dir)));

  # Many of the tools call gcc, which is clang on macOS.
  gccNames = pkgs.runCommand "openwrt-gcc-names" { } ''
    mkdir -p $out/bin
    ln -s ${stdenv.cc}/bin/cc $out/bin/gcc
    ln -s ${stdenv.cc}/bin/c++ $out/bin/g++
  '';

  # A tool that nixpkgs lacks. The host compiler gets no hardening flags, as
  # these tools are not written for them.
  tool =
    name: args:
    stdenv.mkDerivation (
      {
        name = "openwrt-${name}";
        hardeningDisable = [ "all" ];
        enableParallelBuilding = true;
        patches = lib.optionals (builtins.pathExists (../tools + "/${name}/patches")) (patchesOf name);
      }
      # Linux headers that the tools include
      // lib.optionalAttrs isDarwin { NIX_CFLAGS_COMPILE = "-isystem ${../tools/include}"; }
      // args
      // {
        nativeBuildInputs = [ pkgs.zstd ] ++ lib.optional isDarwin gccNames ++ args.nativeBuildInputs or [ ];
      }
    );
  installBin = files: ''
    runHook preInstall
    install -Dm755 -t $out/bin ${files}
    runHook postInstall
  '';

  # Packages run autoreconf, so these keep the versions they are tested with.
  autoconf = pkgs.autoconf.overrideAttrs {
    version = "2.72";
    src = fetch "autoconf-2.72.tar.xz" "ba885c1319578d6c94d46e9b0dceb4014caafe2490e437a0dbca3f270a223f5a";
    patches = [ ];
    doCheck = false;
  };
  automake = (pkgs.automake.override { inherit autoconf; }).overrideAttrs {
    version = "1.18.1";
    src = fetch "automake-1.18.1.tar.gz" "63e585246d0fc8772dffdee0724f2f988146d1a3f1c756a3dc5cfbefa3c01915";
    patches = patchesOf "automake";
    # the patches touch no input of the bootstrap that matters
    postPatch = "find . -exec touch -d @1 {} +";
    doCheck = false;
    doInstallCheck = false;
  };
  libtool = pkgs.libtool.overrideAttrs (old: {
    patches = old.patches or [ ] ++ patchesOf "libtool";
    # ltmain.sh is generated again from the patched files
    nativeBuildInputs = old.nativeBuildInputs or [ ] ++ [ autoconf automake pkgs.help2man pkgs.texinfo ];
    postInstall = old.postInstall or "" + ''
      sed -i 's,\(hardcode_into_libs\)=yes,\1=no,g' $out/bin/libtool
    '';
  });

  # nixpkgs takes / and /usr out of the search paths. cmake.mk needs them, as it
  # prefixes them with staging_dir through CMAKE_FIND_ROOT_PATH.
  cmake = pkgs.cmake.overrideAttrs (old: {
    patches = lib.filter (p: baseNameOf p != "remove-impure-search-paths.patch") old.patches;
  });

  meson = tool "meson" {
    src = fetch "meson-1.11.2.tar.gz" "698feae069cef3ecd4d7aaf281d7df359bdfcf555a9a1564383d3b913fa8a736";
    nativeBuildInputs = [ pkgs.python3 ];
    dontConfigure = true;
    dontBuild = true;
    installPhase = ''
      mkdir -p $out/bin $out/lib/meson
      python3 packaging/create_zipapp.py . --outfile $out/bin/meson.py
      cp ${../tools/meson/files}/* $out/lib/meson/
    '';
    dontFixup = true;
  };

  mkimage = tool "mkimage" {
    src = fetch "u-boot-2026.10.tar.bz2" "3f856da3cbbc93af51ff95fde18588a348b4a26723b01d9841e999d988481015";
    nativeBuildInputs = with pkgs; [ bison flex bc pkg-config ];
    postPatch = "patchShebangs scripts tools";
    # imagetool.h defines variables on macOS
    ${if isDarwin then "NIX_CFLAGS_COMPILE" else null} = "-isystem ${../tools/include} -fcommon";
    configurePhase = ''
      make tools-only_defconfig
      scripts/config --file .config --disable TOOLS_KWBIMAGE \
        --disable TOOLS_LIBCRYPTO --disable TOOLS_MKEFICAPSULE
    '';
    makeFlags = [ "NO_PYTHON=1" "tools-only" ];
    installPhase = installBin "tools/mkimage tools/mkenvimage";
  };

  squashfs4 = pkgs.squashfsTools.overrideAttrs (old: {
    makeFlags = old.makeFlags or [ ] ++ [ "XZ_EXTENDED_OPTIONS=1" ];
    doCheck = false;
  });

  lzma = tool "lzma" {
    src = fetch "lzma-4.65.tar.bz2" "dcbdb5f4843eff638e4a5e8be0e2486a3c5483df73c70823618db8e66f609ec2";
    enableParallelBuilding = false;
    buildPhase = "make -C CPP/7zip/Compress/LZMA_Alone -f makefile.gcc";
    installPhase = "install -Dm755 CPP/7zip/Compress/LZMA_Alone/lzma_alone $out/bin/lzma";
  };

  lzmaOld = tool "lzma-old" {
    src = fetch "lzma-4.32.tar.bz2" "49053e4bb5e0646a841d250d9cb81f7714f5fff04a133216c4748163567acc3d";
    buildInputs = [ pkgs.zlib ];
    enableParallelBuilding = false;
    dontConfigure = true;
    buildPhase = "make -C C/7zip/Compress/LZMA_Lib";
    installPhase = "install -Dm644 C/7zip/Compress/LZMA_Lib/liblzma.a $out/lib/liblzma-old.a";
  };

  extra = [
    (tool "firmware-utils" {
      src = fetch "firmware-utils-2026.12.14~ee373272.tar.zst" "832624d65e29bfe7fa8d2740cd7aecefb24933f9c278ac5d80488c2142fa4543";
      nativeBuildInputs = [ pkgs.cmake ];
      buildInputs = with pkgs; [ openssl zlib ];
    })
    (tool "make-ext4fs" {
      src = fetch "make-ext4fs-2025.05.02~13767a96.tar.zst" "4fc8c5c2a550a3978648411d4bff83730c580b6e54194826461830299b21b680";
      buildInputs = [ pkgs.zlib ];
      installPhase = installBin "make_ext4fs";
    })
    (tool "sstrip" {
      src = fetch "ELFkickers-3.2.tar.gz" "9b81e6c53e0c94fc198d9882eb737156f36d565152dc32118897c77b06a2687c";
      enableParallelBuilding = false;
      preBuild = "mkdir -p bin";
      installPhase = installBin "bin/sstrip";
    })
    (tool "padjffs2" {
      src = ../tools/padjffs2/src;
      installPhase = installBin "padjffs2";
    })
    (tool "patch-image" {
      src = ../tools/patch-image/src;
      buildPhase = ''
        for t in patch-cmdline patch-dtb; do
          $CC -O2 -include endian.h -o $t $t.c
        done
      '';
      installPhase = installBin "patch-cmdline patch-dtb";
    })
    (tool "mklibs" {
      src = fetch "mklibs_0.1.45.tar.xz" "dd92a904b3942566f713fe536cd77dd1a5cfc62243c0e0bc6bb5d866e37422f3";
      nativeBuildInputs = [ pkgs.autoreconfHook ];
      buildInputs = [ pkgs.python3 ];
      CXXFLAGS = "-std=gnu++98" + lib.optionalString isDarwin " -I${../tools/mklibs/include}";
      installPhase = installBin "src/mklibs src/mklibs-copy src/mklibs-readelf/mklibs-readelf";
    })
    (tool "mtd-utils" {
      src = fetch "mtd-utils-2.3.1.tar.bz2" "03d9dc58ad10ea3549d9528f6b17a44d8944e18e96c0f31474f9f977078b83dc";
      nativeBuildInputs = with pkgs; [ autoreconfHook pkg-config ];
      buildInputs = [ pkgs.zlib libuuid pkgs.xz ];
      configureFlags = [
        "--without-tests"
        "--without-crypto"
        "--without-xattr"
        "--without-zstd"
        "--without-lzo"
        "--with-lzma"
      ];
      ${if isDarwin then "preConfigure" else null} = ''
        export CFLAGS="-O2 -I${../tools/mtd-utils/include} -Dloff_t=off_t -D__BYTE_ORDER=BYTE_ORDER \
          -include endian.h -DNO_NATIVE_SUPPORT -include fls.h"
      '';
      buildFlags = [ "mkfs.jffs2" "ubinize" "mkfs.ubifs" ];
      installPhase = installBin "mkfs.jffs2 ubinize mkfs.ubifs";
    })
    (tool "libdeflate" {
      # upstream has no option that names the programs this way
      src = pkgs.libdeflate.src;
      dontConfigure = true;
      buildPhase = ''
        $CC -O2 -o libdeflate-gzip lib/*.c lib/*/*.c programs/{gzip,prog_util,tgetopt}.c
      '';
      installPhase = ''
        ${installBin "libdeflate-gzip"}
        ln -s libdeflate-gzip $out/bin/libdeflate-gunzip
      '';
    })
    (tool "zip" {
      src = fetch "zip30.tar.gz" "f0e8bb1f9b7eb0b01285495a2699df3a4b766784c1765a8f1aeedf63c0806369";
      dontConfigure = true;
      buildPhase = ''make -f unix/Makefile CC="$CC -std=gnu17" zip'';
      installPhase = installBin "zip";
    })
    (tool "7z" {
      src = fetch "7z2606-src.tar.xz" "a4e374c8f864f51df48c2cfd0e1413ec3b2ea030deae852d6a655402ebb61ac4";
      sourceRoot = ".";
      # macOS can not bind threads to a CPU
      ${if isDarwin then "postPatch" else null} = "sed -i '/^ *pthread_setaffinity_np/d' C/Threads.c";
      preBuild = "cd CPP/7zip/Bundles/Alone7z";
      makefile = "makefile.gcc";
      installPhase = installBin "_o/7zr";
    })
    (tool "b43-tools" {
      src = fetch "b43-tools-0~36284a57.tar.zst" "0827f9207bd494b011b073c5905759541d0dfe6ddf20b056cca3c88986a1fdf7";
      nativeBuildInputs = with pkgs; [ bison flex ];
      buildInputs = [ pkgs.python3 ];
      buildPhase = ''
        make -C fwcutter CFLAGS="-O2 -include endian.h" QUIET_SPARSE=:
        make -C assembler CFLAGS="-O2 -include endian.h -Wno-error=int-conversion" LDFLAGS= QUIET_SPARSE=:
      '';
      installPhase = installBin "fwcutter/b43-fwcutter assembler/b43-asm assembler/b43-asm.bin ${../tools/b43-tools/files}/b43-fwsquash.py";
    })
    (tool "squashfs3-lzma" {
      src = fetch "squashfs3.0.tar.gz" "39dbda43cf118536deb746c7730b468702d514a19f4cfab73b710e32908ddf20";
      buildInputs = [ pkgs.zlib lzmaOld ];
      buildPhase = ''
        make -C squashfs-tools CFLAGS="-O2 -D_FILE_OFFSET_BITS=64 -D_LARGEFILE_SOURCE -I." \
          LZMAPATH=${lzmaOld}/lib mksquashfs-lzma unsquashfs-lzma
      '';
      installPhase = ''
        install -Dm755 squashfs-tools/mksquashfs-lzma $out/bin/mksquashfs3-lzma
        install -Dm755 squashfs-tools/unsquashfs-lzma $out/bin/unsquashfs3-lzma
      '';
    })
    (tool "elftosb" {
      src = fetch "elftosb-10.12.01.tar.gz" "77bb6981620f7575b87d136d94c7daa88dd09195959cc75fc18b138369ecd42b";
      # the makefile knows only Linux and Cygwin, and gcc does not link libc++
      ${if isDarwin then "postPatch" else null} = ''
        sed -i -E -e 's/^\tgcc (\$\{OBJ)/\t''${CXX} \1/' -e '/^\.cpp\.o/,/gcc/s/gcc/''${CXX}/' makefile.rules
        sed -i -E 's/(operator ?== ?\(const MemoryRegion ?& ?other\))/\1 const/' common/StExecutableImage.{h,cpp}
      '';
      ${if isDarwin then "makeFlags" else null} = [ "UNAMES=Linux" "LIBS=-lm" ];
      installPhase = installBin "bld/linux/elftosb";
    })
    (tool "sdimage" {
      src = fetch "imx-uuc-2018.11.18~c6536ac5.tar.zst" "c4487635ea06ea6311a28739c58f7f889b888c91b7ccc0398d225b4bcdeb76a3";
      buildFlags = [ "sdimage" ];
      installPhase = installBin "sdimage";
    })
    (tool "cbootimage" {
      src = fetch "cbootimage-1.8.tar.zst" "e38b1e9581524fcabc7b24fff1c18d13f7e3a93accf73c55caf33832249bfd03";
      nativeBuildInputs = [ pkgs.autoreconfHook ];
    })
    (tool "cbootimage-configs" {
      src = fetch "cbootimage-configs-2017.04.13~7c3b458b.tar.zst" "6ba2dde907d3cc403720954738a92431b1f40d562db5815c08971c39374d72a1";
      dontBuild = true;
      installPhase = ''
        mkdir -p $out/share/cbootimage-configs
        cp -r . $out/share/cbootimage-configs/
      '';
    })
    (tool "yafut" {
      src = fetch "yafut-2025.02.18~e342c939.tar.zst" "f5c76edc81477d2b68a7b032487d10fa361c8eaeecfc36908fde2ae828b7e822";
      nativeBuildInputs = [ pkgs.cmake ];
    })
  ];

  # The OpenWrt mirror has only the files for x86_64 Linux. rustc finds its
  # sysroot next to the file the link in staging_dir points to.
  rust = stdenv.mkDerivation (
    let
      version = "1.99.1";
      host = stdenv.hostPlatform.rust.rustcTarget;
      fetchRust = fetchFrom ([ "https://static.rust-lang.org/dist" ] ++ mirrors);
      # include/rust-values.mk has the same hashes
      hash =
        {
          x86_64-unknown-linux-gnu = {
            rustc = "2ff05ff9c08a90861e7f6e4065b40a8b87463b4576186fd613871c3e37f2091f";
            cargo = "53f3521949404d595efb06a55c12c5658d4ed1c75566f33d3d514eaebe70bd8a";
            rust-std = "109b074225bf5b9ea3820890876bfdf4ed161adbfaf94b2b4b5984c85ee5d958";
            llvm-tools = "8429c5117debfb45c22cf2f97712ef00e0e94976c96cf92f661974a458ca7e84";
          };
          aarch64-unknown-linux-gnu = {
            rustc = "acdcdfe09ae1f103aa9a2b7f88903a9588bc2e99288af10e6fbf5514e2e49f25";
            cargo = "5156832e0c1254e9b49a79edabdc6d4c35f32f8fc1cf3ca700f268ff96087ab0";
            rust-std = "e25668477083d6a9ddb87b9beb9c00742225f38233ccb4bfba3afa7a07427f52";
            llvm-tools = "cd1818058908c1c4e99bd2843fe103df255157454e16186ec9cc3b5b5823b39c";
          };
          aarch64-apple-darwin = {
            rustc = "23948a0a9c162fd2952defb3fb0462c44e8fcfd1a4ab8a274a1e1bdb2cf810a3";
            cargo = "685e563d94db1f003ffa5f5831439eec02569b9950b69867953c8213269c1eaf";
            rust-std = "fe79d6ab5a0321de26463999d8c112b8ad3eafbcbcf822d66a2300b45dde1031";
            llvm-tools = "b348db9d79666aee4b5e2ff4269029fffd16815cbd47f47018cd0b06e4f815f5";
          };
        }
        .${host};
    in
    {
      pname = "openwrt-rust";
      inherit version;
      srcs = map (c: fetchRust "${c}-${version}-${host}.tar.xz" hash.${c}) [
        "rustc"
        "cargo"
        "rust-std"
        "llvm-tools"
      ] ++ [
        (fetchRust "rust-src-${version}.tar.xz" "e485a88c45db546b73571df7bebfcb4454ba4fb552c492e25fc5b00eeb5bf22d")
      ];
      sourceRoot = ".";
      nativeBuildInputs = lib.optional isLinux pkgs.autoPatchelfHook;
      buildInputs = lib.optionals isLinux [ stdenv.cc.cc.lib pkgs.zlib ];
      dontStrip = true;
      dontConfigure = true;
      dontBuild = true;
      installPhase = ''
        for i in */install.sh; do bash $i --prefix=$out --disable-ldconfig; done
        rm -rf $out/share $out/etc $out/lib/rustlib/{components,install.log,uninstall.sh,rust-installer-version} \
          $out/lib/rustlib/manifest-*
        install -m755 ${../scripts/rust-cc-wrapper.sh} $out/bin/rust-cc-wrapper
        ln -s rust-cc-wrapper $out/bin/rust-cxx-wrapper
      '';
    }
  );

  gnulib = tool "gnulib" {
    src = fetch "gnulib-2026.07.04~b22f5a30.tar.zst" "d1423a784794e3e08bd03b397544821ece257aa748566386bd97219d1edf98d5";
    dontConfigure = true;
    dontBuild = true;
    installPhase = ''
      mkdir -p $out/bin $out/share/aclocal
      cp -r . $out/share/gnulib
      cp m4/*.m4 $out/share/aclocal/
      ln -s ../share/gnulib/gnulib-tool $out/bin/gnulib-tool
    '';
    dontFixup = true;
  };

  # Files and programs under the names the buildroot expects.
  names = pkgs.runCommand "openwrt-tool-names" { } ''
    mkdir -p $out/bin $out/share/aclocal
    cd $out/bin
    ln -s ${automake}/bin/aclocal aclocal.real
    install -m755 ${../tools/automake/files/aclocal} aclocal
    for api in 11 12 13 14 15 16 17 18; do ln -s aclocal aclocal-1.$api; done
    ln -s ${lib.getBin pkgs.pkgconf-unwrapped}/bin/pkgconf pkg-config.real
    install -m755 ${../tools/pkgconf/files/pkg-config} pkg-config
    ln -s ${squashfs4}/bin/mksquashfs mksquashfs4
    ln -s ${squashfs4}/bin/unsquashfs unsquashfs4
    ln -s ${lib.getBin pkgs.lz4}/bin/lz4 lz4c
    install -m755 ${../tools/missing-macros/src/bin}/* .
    for t in texi2any texi2pdf texi2dvi pdftexi2dvi texi2html; do ln -s makeinfo $t; done
    cp ${../tools/missing-macros/src/m4}/*.m4 $out/share/aclocal/
  '';

  llvm = pkgs.llvmPackages_23;
  llvmBpf = pkgs.runCommand "openwrt-llvm-bpf" { } ''
    mkdir -p $out/llvm-bpf/bin $out/llvm-bpf/lib
    ln -s ${llvm.clang-unwrapped}/bin/* ${llvm.llvm}/bin/* ${llvm.lld}/bin/* $out/llvm-bpf/bin/ || true
    ln -s ${lib.getLib llvm.libclang}/lib/* $out/llvm-bpf/lib/
    echo ${llvm.llvm.version} > $out/llvm-bpf/.llvm-version
  '';

  # staging_dir is not in the search path of the loader, so host programs
  # link these statically, as they did with the libraries of tools/.
  libresslStatic =
    (pkgs.callPackages (pkgs.path + "/pkgs/by-name/li/libressl/default.nix") { buildShared = false; }).libressl_4_4;
  staticLib = p: p.override { stdenv = static; };
  # nixpkgs has no package of its own for it on macOS
  libuuid = if isLinux then pkgs.libuuid else pkgs.util-linux;
  elfutilsStatic =
    if isLinux then
      staticLib (pkgs.elfutils.override { enableDebuginfod = false; })
    else
      import ./elfutils.nix {
        inherit tool;
        inherit (pkgs) zlib;
        src = fetch "elfutils-0.197.tar.bz2" "1fdf525f22dcf796d99a99ba3ea00a1f7b1ae5421bc62e8443a708920b99b904";
        nativeBuildInputs = [ autoconf automake libtool gnulib ] ++ (with pkgs; [ bison flex gnum4 pkg-config python3 ]);
      };
  libraries = with pkgs; [
    zlib.static
    zlib.dev
    (xz.override { enableStatic = true; })
    (zstd.override { static = true; })
    (staticLib expat)
    (gmp.override { withStatic = true; })
    (staticLib mpfr)
    (staticLib libmpc)
    (staticLib isl)
    (staticLib libuuid)
    elfutilsStatic
    libresslStatic
    (staticLib lzo)
    (staticLib flex)
  ];
  # Only archives, or the linker would prefer the shared ones next to them.
  staticFiles = pkgs.runCommand "openwrt-host-libraries" { } ''
    mkdir -p $out/lib/pkgconfig $out/include
    for p in ${lib.concatMapStringsSep " " (p: toString (map (o: p.${o}) p.outputs)) libraries}; do
      [ ! -d $p/include ] || cp -rsf --no-preserve=mode $p/include/. $out/include/
      for f in $p/lib/*.a; do [ ! -e $f ] || ln -sf $f $out/lib/; done
      # tools/pkgconf/files/pkg-config sets prefix_host to staging_dir/host
      for f in $p/{lib,share}/pkgconfig/*.pc; do
        [ ! -e $f ] || sed -E 's,/nix/store/[^/ ]+/(lib|include),''${prefix_host}/\1,g' $f > $out/lib/pkgconfig/''${f##*/}
      done
    done
    sed -i '1i prefix_host=/usr' $out/lib/pkgconfig/*.pc
  '';

  only = paths: pathsToLink: pkgs.buildEnv {
    name = "openwrt-tools-part";
    ignoreCollisions = true;
    inherit paths pathsToLink;
  };

  # nixpkgs has no pahole and sparse for macOS, and elfutils is the one above.
  programs = map lib.getBin (lib.filter (lib.meta.availableOn stdenv.hostPlatform) (
    with pkgs;
    [
      autoconf automake bc bison bzip2 ccache cmake cpio e2fsprogs elfutils
      erofs-utils fakeroot findutils flex gengetopt genext2fs gnum4 gnupatch
      gnused gnutar gzip libtool lz4 lzop mold mtools ninja pahole patchelfUnstable
      quilt libresslStatic rust-bindgen-unwrapped rust-cbindgen sccache sparse util-linux
      xxhash xz zstd
      dosfstools
    ]
  ) ++ lib.optional isDarwin elfutilsStatic
  );
in
pkgs.buildEnv {
  name = "openwrt-host-tools";
  # earlier entries win
  ignoreCollisions = true;
  paths = [ names meson mkimage lzma (only [ rust ] [ "/bin" "/lib/rustlib" ]) gnulib staticFiles llvmBpf ]
    ++ extra
    ++ [
      pkgs.autoconf-archive
      pkgs.corrosion
      pkgs.pkgconf-unwrapped # pkg.m4
      libtool
      autoconf
      automake
      cmake
      (lib.getLib pkgs.fakeroot)
    ]
    # without the shared libraries, which the linker would prefer
    ++ [ (only programs [ "/bin" ]) ]
    ++ [ pkgs.bison ];
  pathsToLink = [
    "/bin"
    "/include"
    "/lib"
    "/llvm-bpf"
    "/share/aclocal"
    "/share/aclocal-1.18"
    "/share/bison"
    "/share/cbootimage-configs"
    "/share/gnulib"
    "/share/libtool"
  ];
  postBuild = ''
    shared="$(find -L $out/lib -maxdepth 1 -name '*${if isDarwin then ".dylib" else ".so*"}' ! -name 'libfakeroot*')"
    [ -z "$shared" ] || { echo "shared libraries for the host: $shared"; exit 1; }
  '';
}
