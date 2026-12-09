# Handover: Linksys LGS352MPC v2 (RTL9311) support

## State

- Branch `lgs352mpc-v2`, one WIP commit on top of `3d292e894e`:
  `WIP: realtek: add support for Linksys LGS352MPC v2` (unsigned, it may
  need force-pushing to `aparcar/lgs352mpc-v2`).
- Files touched:
  - `target/linux/realtek/dts/rtl9311_linksys_lgs352mpc-v2.dts`: includes
    the LGS352C DTS and adds the PoE MCU plus 48 PSE PIs (`phyN` -> `pse_piN`)
  - `target/linux/realtek/image/rtl931x_nand.mk`: shared `Device/linksys_lgs352`
    base, new `linksys_lgs352mpc-v2` (LINKSYS_MODEL 60422070,
    `kmod-pse-realtek-mcu-i2c`)
  - `base-files`: `02_network`, `hwmon_fancontrol` (LGS352C fan curve),
    `platform.sh` (nand_do_upgrade)
- Hardware tested: the I2C client `5-002a` shows up (bus 5 = `i2c_mst2` SDA
  line 10). The first test image had no PSE driver: its stale `.config` had
  `kmod-pse-realtek-mcu-i2c` stored as "not set". The rebuild with the driver
  has not been tested yet.

## Device facts (from serial + U-Boot env)

- U-Boot `magic_number=0x60422070` means LGS352MPC **v2**,
  `boardmodel=RTL9311_6x8218D_6XGE_DEMO` (same as the LGS352C)
- Flash: 2 MiB NOR (LOADER/BDINFO/SYSINFO), 128 MiB SPI-NAND
  (`ubifs` 64M @0, `runtime1` @0x4000000, `runtime2` @0x5e00000), same as the LGS352C
- Vendor boot log: `PoE Type: RTL8238B/I2C with Nuvoton`, `MCU Type: Nuvoton
  M0516LDE`, `MCU version: 0x1009`. This is the same PoE setup as the LGS328MPC v2.
- Install: same as the LGS328MPC v2 (commit `8e724fc3b3`). Interrupt U-Boot
  with `acp`, then `rtk network on`, tftpboot the initramfs, `bootm`,
  `fw_setsys bootpartition 0`, sysupgrade.

## Vendor firmware reverse engineering

Firmware: `https://downloads.linksys.com/support/assets/firmware/LGS352C-LGS352MPC_v1.01.02.01.imag`
(tar after a 64-byte header, then `image/series_vmlinux.bix` = uImage, lzma
kernel with an embedded gzip cpio; the userland is `bin/Mercury.snos`, a
MIPS BE ELF with dynsym). The work dir `tmp/lgs352mpc-fw/` (gitignored, about
260 MB) does not carry over to another host, so rerun the extraction there.

- `Sn_rtk_9313_48p_4x_RTL8238b_PoEHwInit` (0xf955dc) fills a Realtek SDK
  `i2c_devConf` struct (on the stack at s8+32) and calls `drv_i2c_dev_init`
  through the stub 0x8a0800:
  `+0 dev_id=5, +4 intf=1 (HW controller 1 = SCL1), +8 addr (runtime),
  +12 mem_addr_width=0, +16 data_width=0, +20 read_type=0, +24 clk=12,
  +28 =1, +32 =1, +36 SDA line = 10, +40 =0, +44 =0`.
  `r9310_i2c_dev_init` bounds-checks +36 against 12, which matches the 12 SDA lines.
- Cross-check: `Sn_rtk_9302b_24p_4x_RTL8238b_PoEHwInit` (LGS328MPC v2) gives
  intf 1 with SDA 0, i.e. GPIO17/GPIO9, which matches the in-tree LGS328MPC v2 DTS.
- MCU address: `SnBoardPoeSlaveAddrGet` returns a value found by scanning at
  runtime. 0x2a (from the LGS328MPC v2) is confirmed present on the device.
- `mem_addr_width=0` means plain I2C transfers, so the MCU likely needs plain
  I2C, not SMBus.
- Port tables (`pPoeMcuPortMapping_rtk_9310_48p_4x` @0x2602298):
  `3,2,1,0, 7,6,5,4, ...` (reversed within groups of 4). The LGS328MPC v2 has the same
  table and maps PIs one to one in-tree. Port mapping is unverified.

## Open questions / next steps

1. Boot the rebuilt initramfs, then run `dmesg | grep -i pse`,
   `ls /sys/class/pse-pd/`, `ethtool --show-pse lan1`.
2. If `realtek,pse-mcu-gen2-smbus` fails (bad replies or timeouts), the MCU
   needs plain I2C. The `i2c-rtl9300` driver is SMBus-only, and adding
   `I2C_FUNC_I2C` would switch SFP to I2C mode on every RTL93xx board, so
   don't do that. Instead bit-bang with `i2c-gpio` plus `realtek,pse-mcu-gen2-i2c`,
   as on the LGS328MPC v2. That needs the RTL9310 GPIO numbers of
   **SCL1** and **SDA10**, which are not found yet (not in the vendor SDK or the tree).
3. Verify the port mapping: a PD on front port 1 should power `lan1`. If it shows
   on lan4, switch `pses` to the vendor's reversal within groups of 4.
4. Not done: PoE LEDs, LED-mode button, a separate fan curve for the PoE model
   (it uses the LGS352C LM63 curve).
5. Before upstreaming: drop WIP, sign the commit, write a proper commit message
   with hardware specs and install instructions (template: `8e724fc3b3`).

## Build notes (macOS host)

- The `.config` needs `CONFIG_PKG_ASLR_PIE_NONE=y`. With MIPS16, gcc 15.3 and
  binutils 2.46, PIE breaks the procd link (`R_MIPS16_26 ... -fPIC`).
- Debug packages: `i2c-tools` (`./scripts/feeds install i2c-tools`),
  `ethtool-full` (needed for `--show-pse`).
- If a `.config` predates the device's `DEVICE_PACKAGES`, it keeps
  `# CONFIG_PACKAGE_kmod-pse-realtek-mcu-i2c is not set`. Remove that line,
  set the package to `=y` and run `make defconfig`.
- Local uncommitted fix: `tools/7z/patches/7-zip-musl.patch` guards
  `pthread_setaffinity_np` with `#ifdef Z7_AFFINITY_SUPPORTED`. It is needed on
  macOS. The file has CRLF line endings, so keep them.
