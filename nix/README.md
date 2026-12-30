# Host tools and toolchain from Nix (experiment)

Nix builds `tools/` and `toolchain/` with OpenWrt's own Makefiles, patches and
options in its sandbox. `make` then only builds packages and images. Nothing
changes for a build without Nix.

	nix develop                 # shell with the host prerequisites
	make menuconfig             # set CONFIG_DEVEL and CONFIG_AUTOREMOVE
	nix/setup.sh                # build or fetch the toolchain, install it
	make -j$(nproc)

| File | Purpose |
| --- | --- |
| `host.nix` | derivations `tools-<board>-<subtarget>` and `toolchain-<board>-<subtarget>` |
| `sources.json` | hashes of all sources, written by `update-sources.sh` |
| `setup.sh` | checks `.config`, builds the output and installs it |
| `install.sh` | copies an output into a buildroot and refreshes the stamps |

The output holds `staging_dir` and the empty stamp files of `build_dir`, like
the archives for `scripts/ext-tools.sh`. `make` checks these stamps, so a tool
that the output lacks, or whose files differ, is built in the buildroot.

Limits:

- `CONFIG_AUTOREMOVE=y` is required. Without it the stamps of `tools/` are named
  after paths and times instead of file contents.
- Only the default toolchain options of a target are covered. `setup.sh` stops
  when `.config` asks for others.
- `sources.json` must be updated with each version bump in `tools/` or
  `toolchain/`, and with each kernel update.
- A change in `include/`, `scripts/`, `config/` or `tools/` rebuilds everything,
  a change of the kernel patches of a target rebuilds its toolchain.
- Only x86_64-linux build hosts.
- Only a build of the OpenWrt One image (mediatek/filogic) is tested, not on the
  device. SDK, ImageBuilder and NixOS hosts are untested.
