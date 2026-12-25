include $(TOPDIR)/rules.mk
include $(INCLUDE_DIR)/kernel.mk

PKG_NAME:=bcm27xx-gpu-fw
PKG_VERSION:=2026.09.15
PKG_VERSION_REAL:=1.$(subst .,,$(PKG_VERSION))
PKG_RELEASE:=1

PKG_SOURCE:=raspi-firmware_$(PKG_VERSION_REAL).orig.tar.xz
PKG_SOURCE_URL:=https://github.com/raspberrypi/firmware/releases/download/$(PKG_VERSION_REAL)
PKG_HASH:=0a58f1e9f1e2e981f52eb2eea5d9ffb2a7f65ebacebca5c01066b90048c48bba

PKG_FLAGS:=nonshared

include $(INCLUDE_DIR)/package.mk

TAR_OPTIONS+=--strip-components 1
TAR_CMD=$(HOST_TAR) -C $(1) $(TAR_OPTIONS)

define Package/bcm27xx-gpu-fw
  SECTION:=boot
  CATEGORY:=Boot Loaders
  DEPENDS:=@(TARGET_bcm27xx&&!TARGET_bcm27xx_bcm2712)
  TITLE:=bcm27xx-gpu-fw
  DEFAULT:=y if TARGET_bcm27xx && !TARGET_bcm27xx_bcm2712
endef

define Package/bcm27xx-gpu-fw/description
  GPU and kernel boot firmware for bcm27xx.
endef

define Build/Compile
	true
endef

define Package/bcm27xx-gpu-fw/install
	true
endef

define Build/InstallDev
	mkdir -p $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/bootcode.bin $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/LICENCE.broadcom $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/start.elf $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/start_cd.elf $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/start_db.elf $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/start_x.elf $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/start4.elf $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/start4cd.elf $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/start4db.elf $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/start4x.elf $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/fixup.dat $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/fixup_cd.dat $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/fixup_db.dat $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/fixup_x.dat $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/fixup4.dat $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/fixup4cd.dat $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/fixup4db.dat $(STAGING_DIR_IMAGE)
	$(CP) $(PKG_BUILD_DIR)/boot/fixup4x.dat $(STAGING_DIR_IMAGE)
endef

$(eval $(call BuildPackage,bcm27xx-gpu-fw))
