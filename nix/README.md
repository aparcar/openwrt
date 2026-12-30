# Host tools and toolchain from Nix (experiment)

`make` has no rules for host tools any more. They come from `nix/tools.nix`:
stock tools from nixpkgs, plus the ones that nixpkgs lacks or that OpenWrt
patches. `tools/Makefile` only links the result into `staging_dir/host`, so
building requires Nix.

	nix develop                 # shell with the prerequisites and host tools
	make menuconfig
	make -j$(nproc)

`make` builds the toolchain from `toolchain/` as before. To take it from Nix as
well, set CONFIG_DEVEL and CONFIG_AUTOREMOVE, and run `nix/setup.sh` before
`make`.

| File | Purpose |
| --- | --- |
| `tools.nix` | `.#tools`, the content of `staging_dir/host`, with its source hashes |
| `host.nix` | prerequisites, and `.#toolchain-<board>-<subtarget>` |
| `sources.json` | hashes of the toolchain sources, written by `update-sources.sh` |
| `setup.sh` | checks `.config`, builds the toolchain and installs it |
| `install.sh` | copies a toolchain into a buildroot and refreshes the stamps |

`tools/<name>/` holds the patches, files and sources that `tools.nix` uses. The
Makefiles there are not read any more.

Limits:

- Every target gets the same tools, whatever `.config` says. Options that select
  a tool or a version of it, such as the ones for Rust and LLVM, have no effect
  on it. e500v2 targets need a patched Rust, which is missing.
- After an update of the tools, files that the new version no longer has stay in
  `staging_dir/host` until `make dirclean`.
- The prebuilt toolchain covers only the default options of a target. `setup.sh`
  stops when `.config` asks for others.
- `sources.json` must be updated with each version bump in `toolchain/` and with
  each kernel update.
- A change in `include/`, `scripts/` or `config/`, or of the kernel patches of a
  target, rebuilds the prebuilt toolchain.
- Only x86_64-linux build hosts. Some packages call `/bin/bash`, which NixOS does
  not have.
- SDK and ImageBuilder archives do not work without Nix: they copy
  `staging_dir/host/bin`, which holds links into the Nix store.
- Tested with one image, OpenWrt One (mediatek/filogic), not on the device.
