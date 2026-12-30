# SPDX-License-Identifier: GPL-2.0-only
{
  description = "OpenWrt build host: prerequisites, host tools and cross toolchain";

  inputs.nixpkgs.url = "https://channels.nixos.org/nixos-26.11/nixexprs.tar.xz";

  outputs =
    { nixpkgs, ... }:
    let
      inherit (nixpkgs) lib;
      # nix/tools.nix names the prebuilt Rust toolchains of these.
      forAllSystems = f: lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ] (s: f nixpkgs.legacyPackages.${s});
      hostFor = pkgs: import ./nix/host.nix { inherit pkgs lib; };
    in
    {
      # .#tools and .#toolchain-<board>-<subtarget>
      packages = forAllSystems (pkgs: (hostFor pkgs).packages);

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = (hostFor pkgs).prerequisites
            ++ lib.optional pkgs.stdenv.hostPlatform.isLinux (hostFor pkgs).ltoBinutils;
          # tools/Makefile links these into staging_dir/host
          OPENWRT_HOST_TOOLS = (hostFor pkgs).hostTools;
          # OpenWrt sets the hardening flags of target code itself, and the
          # host tools are not written for the ones nixpkgs adds.
          hardeningDisable = [ "all" ];
          # Some packages take these from the environment for target code.
          shellHook = ''
            unset AR AS CC CXX LD NM OBJCOPY OBJDUMP RANLIB READELF SIZE STRINGS STRIP
            unset SOURCE_DATE_EPOCH
          '';
        };
      });
    };
}
