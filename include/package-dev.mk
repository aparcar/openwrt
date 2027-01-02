# SPDX-License-Identifier: GPL-2.0-only
#
# Development packages
#
# <source>-dev holds what a source package stages for other packages to
# build against. Only sources whose Build/InstallDev writes to $(1) or $(2)
# have one, not those that only stage files for the image build.
#
# Contents:
# - The staged headers, static libraries, pkg-config files and *-config
#   scripts, with paths relative to $(STAGING_DIR), so both
#   "apk add --root $(STAGING_DIR)" and "apk add" on a device work.
# - Files that a package of the same source also ships, like shared
#   libraries, are left out and that package is a dependency instead, as two
#   packages cannot own the same file.
# - What only the SDK needs, below $(DEVPKG_SDK_DIR), as a tree to copy over
#   $(STAGING_DIR): unstripped copies of the files left out (the linker
#   cannot use sstripped libraries), tools for the build host,
#   $(PKG_INFO_DIR) files and the symbols of kernel modules.
#
# Dependencies: the development packages of all target sources the source
# needs to build, see src_dev_depends in scripts/package-metadata.pl.
#
# Names: a build variant is <source>-<variant>-dev and provides
# <source>-dev. PKG_DEV_PROVIDES adds names, for example of a package it
# replaces. No other package may use these names.
#
# Repository: <repository>-dev, next to that of the source, so that devices
# and the image build do not read them by default.
#
# Build paths: text files have placeholders instead of $(STAGING_DIR) and
# $(TOPDIR) and are listed in usr/share/devpkg/<name>.relocate. On a device a
# post-install script points them to /. Absolute symlinks into $(STAGING_DIR)
# are made relative.

# Build/InstallDev and the Build/InstallDev/<name> it uses, unexpanded, as the
# metadata must not depend on .config
DEVPKG_INSTALLDEV = $(value Build/InstallDev) \
	$(foreach var,$(filter Build/InstallDev/%,$(.VARIABLES)), \
		$(if $(findstring $(var),$(value Build/InstallDev)),$(value $(var))))
# 1 if it writes to $(1) or $(2). The default of cmake.mk needs CMAKE_INSTALL.
DEVPKG_CREATE = $(if $(strip $(if $(findstring $$(CMAKE_INSTALL),$(value Build/InstallDev)),$(CMAKE_INSTALL), \
	$(or $(findstring $$(1),$(DEVPKG_INSTALLDEV)),$(findstring $$(2),$(DEVPKG_INSTALLDEV))))),1)

DEVPKG_SRCNAME := $(PKG_DIR_NAME)
DEVPKG_NAME := $(DEVPKG_SRCNAME)$(if $(BUILD_VARIANT),-$(BUILD_VARIANT))-dev
DEVPKG_SDK_DIR := usr/share/devpkg/sdk/$(DEVPKG_NAME)
DEVPKG_VERSION = $(if $(PKG_VERSION),$(PKG_VERSION)$(if $(PKG_RELEASE),-r$(PKG_RELEASE)),$(PKG_RELEASE))
DEVPKG_DIR = $(call FeedPackageDir,$(DEVPKG_NAME))-dev
DEVPKG_FILE = $(DEVPKG_DIR)/$(DEVPKG_NAME)-$(DEVPKG_VERSION).apk
DEVPKG_TMP_DIR := $(TMP_DIR)/devpkg-$(DEVPKG_NAME)
# The development packages of the build dependencies, those of one build
# variant if it is one
DEVPKG_DEPENDS = $(strip $(if $(BUILD_VARIANT), \
	$(Source/$(DEVPKG_SRCNAME)/$(BUILD_VARIANT)/devdepends), \
	$(Source/$(DEVPKG_SRCNAME)/devdepends)))
DEVPKG_STAGING_PLACEHOLDER := @OPENWRT_STAGING_DIR@
DEVPKG_TOPDIR_PLACEHOLDER := @OPENWRT_TOPDIR@
DEVPKG_PROVIDES = $(strip \
	$(if $(BUILD_VARIANT),$(DEVPKG_SRCNAME)-dev=$(DEVPKG_VERSION)) \
	$(foreach name,$(PKG_DEV_PROVIDES),$(name)=$(DEVPKG_VERSION)))

# <binary package>:<apk dependency> of the packages of this source that are
# built and their names with what they provide, added by BuildTarget/ipkg
DEVPKG_RUNTIME :=
DEVPKG_PKGINFO :=

# 1: tree, 2: package name
define DevPackage/Relocate
	(cd $(1) && \
		grep -rlIF -e '$(TOPDIR)' . | sed 's|^\./||' | sort \
	) > $(DEVPKG_TMP_DIR)/$(2).relocate
	while read -r file; do \
		$(SED) 's|$(STAGING_DIR)|$(DEVPKG_STAGING_PLACEHOLDER)|g; s|$(TOPDIR)|$(DEVPKG_TOPDIR_PLACEHOLDER)|g' \
			"$(1)/$$$$file"; \
	done < $(DEVPKG_TMP_DIR)/$(2).relocate
	if [ -s $(DEVPKG_TMP_DIR)/$(2).relocate ]; then \
		mkdir -p $(1)/usr/share/devpkg; \
		mv $(DEVPKG_TMP_DIR)/$(2).relocate $(1)/usr/share/devpkg/; \
	fi
endef

# 1: tree, 2: package name, 3: output file, 4: description, 5: depends,
# 6: provides, 7: further arguments
define DevPackage/Pack
	SOURCE_DATE_EPOCH=0 $(FAKEROOT) $(STAGING_DIR_HOST)/bin/apk mkpkg \
	  --info "name:$(2)" \
	  --info "version:$(DEVPKG_VERSION)" \
	  --info "description:$(strip $(4))" \
	  --info "arch:$(ARCH_PACKAGES)" \
	  --info "license:$(PKG_LICENSE)" \
	  --info "origin:$(patsubst $(TOPDIR)/%,%,$(if $(__pkg_source_makefile),$(__pkg_source_makefile),$(CURDIR)))" \
	  --info "maintainer:$(PKG_MAINTAINER)" \
	  --info "tags:openwrt:devpkg=$(DEVPKG_SRCNAME)" \
	  --info "depends:$(strip $(5))" \
	  $(if $(strip $(6)),--info "provides:$(strip $(6))") \
	  $(7) \
	  --files "$(1)" \
	  $(if $(CONFIG_SIGN_EACH_PACKAGE),--sign $(BUILD_KEY_APK_SEC),) \
	  --output "$(3)"
endef

define Build/DevPackage
  $(DEVPKG_FILE) : export PATH=$$(TARGET_PATH_PKG)
  $(DEVPKG_FILE): $(STAMP_INSTALLED) $(INCLUDE_DIR)/package-dev.mk
	rm -rf $(DEVPKG_TMP_DIR)
	rm -f $(DEVPKG_DIR)/$(DEVPKG_NAME)-[0-9]*.apk
	mkdir -p $(DEVPKG_TMP_DIR)/target $(DEVPKG_TMP_DIR)/sdk $(DEVPKG_DIR)
	tar -C $(STAGING_DIR) --no-recursion --ignore-failed-read -cf - \
		-T $(STAGING_DIR)/packages/$(STAGING_FILES_LIST) | \
		tar -C $(DEVPKG_TMP_DIR)/target -xf -
	(cd $(DEVPKG_TMP_DIR)/target && find . -type l | sed 's|^\./||') | \
	while read -r link; do \
		target="$$$$(readlink "$(DEVPKG_TMP_DIR)/target/$$$$link")"; \
		case "$$$$target" in \
		$(STAGING_DIR)/*) \
			ln -sfn "$$$$(realpath -s -m --relative-to="$$$$(dirname "$(STAGING_DIR)/$$$$link")" "$$$$target")" \
				"$(DEVPKG_TMP_DIR)/target/$$$$link";; \
		$(TOPDIR)/*) \
			echo "WARNING: $(DEVPKG_NAME): symlink $$$$link points out of the staging directory to $$$$target" >&2;; \
		esac; \
	done
	[ ! -e $(DEVPKG_TMP_DIR)/target/host ] || mv $(DEVPKG_TMP_DIR)/target/host $(DEVPKG_TMP_DIR)/sdk/
	for spec in $$(DEVPKG_RUNTIME); do \
		dir="$(PKG_BUILD_DIR)/.pkgdir/$$$${spec%%:*}"; \
		[ -d "$$$$dir" ] || continue; \
		(cd "$$$$dir" && find . ! -type d | sed 's|^\./||') | \
		while read -r file; do \
			[ -e "$(DEVPKG_TMP_DIR)/target/$$$$file" ] || \
				[ -L "$(DEVPKG_TMP_DIR)/target/$$$$file" ] || continue; \
			mkdir -p "$$$$(dirname "$(DEVPKG_TMP_DIR)/sdk/$$$$file")"; \
			mv "$(DEVPKG_TMP_DIR)/target/$$$$file" "$(DEVPKG_TMP_DIR)/sdk/$$$$file"; \
			echo "$$$${spec#*:}"; \
		done; \
	done | sort -u > $(DEVPKG_TMP_DIR)/runtime
	mkdir -p $(DEVPKG_TMP_DIR)/sdk/$(patsubst $(STAGING_DIR)/%,%,$(PKG_INFO_DIR))
	for name in $$(DEVPKG_PKGINFO); do \
		for file in $(PKG_INFO_DIR)/$$$$name.provides $(PKG_INFO_DIR)/$$$$name.version \
				$(PKG_INFO_DIR)/$$$$name.missing $(PKG_INFO_DIR)/$$$$name.license; do \
			[ ! -f "$$$$file" ] || \
				cp "$$$$file" $(DEVPKG_TMP_DIR)/sdk/$(patsubst $(STAGING_DIR)/%,%,$(PKG_INFO_DIR))/; \
		done; \
	done
	$(if $(PKG_SYMVERS_DIR), \
		if [ -f $(PKG_SYMVERS_DIR)/$(PKG_NAME)$(if $(BUILD_VARIANT),.$(BUILD_VARIANT)).symvers ]; then \
			mkdir -p $(DEVPKG_TMP_DIR)/sdk/symvers; \
			cp $(PKG_SYMVERS_DIR)/$(PKG_NAME)$(if $(BUILD_VARIANT),.$(BUILD_VARIANT)).symvers $(DEVPKG_TMP_DIR)/sdk/symvers/; \
		fi)
	find $(DEVPKG_TMP_DIR)/target $(DEVPKG_TMP_DIR)/sdk -mindepth 1 -depth -type d -empty -delete
	if [ -n "$$$$(ls -A $(DEVPKG_TMP_DIR)/sdk)" ]; then \
		mkdir -p $(DEVPKG_TMP_DIR)/target/$(DEVPKG_SDK_DIR); \
		cp -a $(DEVPKG_TMP_DIR)/sdk/. $(DEVPKG_TMP_DIR)/target/$(DEVPKG_SDK_DIR)/; \
	fi
	$(call DevPackage/Relocate,$(DEVPKG_TMP_DIR)/target,$(DEVPKG_NAME))
	( \
		echo '#!/bin/sh'; \
		echo 'list="$$$${IPKG_INSTROOT}/usr/share/devpkg/$(DEVPKG_NAME).relocate"'; \
		echo '[ -f "$$$$list" ] || exit 0'; \
		echo 'while read -r file; do'; \
		echo '	sed -i -e "s|$(DEVPKG_STAGING_PLACEHOLDER)||g" -e "s|$(DEVPKG_TOPDIR_PLACEHOLDER)||g" "$$$${IPKG_INSTROOT}/$$$$file"'; \
		echo 'done < "$$$$list"'; \
	) > $(DEVPKG_TMP_DIR)/post-install
	$(call DevPackage/Pack,$(DEVPKG_TMP_DIR)/target,$(DEVPKG_NAME),$$@, \
		Development files of $(PKG_NAME)$(if $(BUILD_VARIANT), ($(BUILD_VARIANT))), \
		$$(DEVPKG_DEPENDS) $$$$(cat $(DEVPKG_TMP_DIR)/runtime),$(DEVPKG_PROVIDES), \
		$$$$([ ! -f $(DEVPKG_TMP_DIR)/target/usr/share/devpkg/$(DEVPKG_NAME).relocate ] || \
			echo --script post-install:$(DEVPKG_TMP_DIR)/post-install \
				--script post-upgrade:$(DEVPKG_TMP_DIR)/post-install))
	rm -rf $(DEVPKG_TMP_DIR)

  $(_pkg_target)compile: $(DEVPKG_FILE)
endef
