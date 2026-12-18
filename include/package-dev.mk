# SPDX-License-Identifier: GPL-2.0-only
#
# Development packages
#
# A development package holds everything a source package stages for other
# packages to build against, that is the result of its Build/InstallDev:
# headers, libraries, pkg-config files and *-config scripts. Its paths are
# relative to $(STAGING_DIR), which matches the root of a device, so it is
# installed to an SDK with "apk add --root $(STAGING_DIR)" and to a device
# with "apk add". It is split in two:
#
# <source>-dev        the target files. Files that a package of the same
#                     source ships, like the shared libraries, are left out
#                     and that package is a dependency instead, so it can be
#                     installed next to it on a device. It also depends on
#                     the development packages of all target sources the
#                     source package needs to build (see src_dev_depends in
#                     scripts/package-metadata.pl).
# <source>-dev-sdk    what only the SDK needs: the files staged below
#                     $(STAGING_DIR)/host, tools that run on the build host,
#                     the unstripped copies of the files left out of
#                     <source>-dev, as the linker cannot use sstripped
#                     libraries, and the $(PKG_INFO_DIR) files of these
#                     packages (provided libraries, ABI version) that
#                     packaging the packages depending on them needs. It
#                     replaces the packages that ship these files. Only created if there are any, installed with
#                     <source>-dev where the package $(DEVPKG_SDK_MARKER) is
#                     installed (install-if), so never on a device.
#
# Build variants use <source>-<variant>-dev, providing <source>-dev. No
# other package may use these names; PKG_DEV_PROVIDES adds more names, for
# example those of development packages it replaced. Development packages
# are stored in the repository of the packages of their source.
#
# Absolute paths of the build tree in text files are replaced by
# @OPENWRT_STAGING_DIR@ (for $(STAGING_DIR)) and @OPENWRT_TOPDIR@ (for the
# rest of $(TOPDIR)), the files that had them are listed in
# usr/share/devpkg/<name>.relocate. On a device a post-install script points
# them to /, in an SDK scripts/devpkg-install.sh points them to its tree.
# Absolute symlinks into $(STAGING_DIR) are made relative.

# 1 if Build/InstallDev stages anything for other packages: it, or a
# Build/InstallDev/<name> it uses, writes to $(1) or $(2). The default of
# cmake.mk stages if CMAKE_INSTALL is set. Bootloaders and firmware use
# Build/InstallDev for $(STAGING_DIR_IMAGE) only, they do not get
# development packages. Used for the metadata (Build-Dev, see
# package-dumpinfo.mk) and the build, so both agree.
DEVPKG_INSTALLDEV = $(value Build/InstallDev) \
	$(foreach var,$(filter Build/InstallDev/%,$(.VARIABLES)), \
		$(if $(findstring $(var),$(value Build/InstallDev)),$(value $(var))))
DEVPKG_STAGES = $(if $(strip \
	$(if $(findstring $$(CMAKE_INSTALL),$(value Build/InstallDev)), \
		$(CMAKE_INSTALL), \
		$(or $(findstring $$(1),$(DEVPKG_INSTALLDEV)),$(findstring $$(2),$(DEVPKG_INSTALLDEV))))),1)

DEVPKG_SRCNAME := $(PKG_DIR_NAME)
DEVPKG_NAME := $(DEVPKG_SRCNAME)$(if $(BUILD_VARIANT),-$(BUILD_VARIANT))-dev
DEVPKG_SDK_NAME := $(DEVPKG_NAME)-sdk
DEVPKG_VERSION = $(if $(PKG_VERSION),$(PKG_VERSION)$(if $(PKG_RELEASE),-r$(PKG_RELEASE)),$(PKG_RELEASE))
DEVPKG_DIR = $(call FeedPackageDir,$(DEVPKG_NAME))
DEVPKG_FILE = $(DEVPKG_DIR)/$(DEVPKG_NAME)-$(DEVPKG_VERSION).apk
DEVPKG_SDK_FILE = $(DEVPKG_DIR)/$(DEVPKG_SDK_NAME)-$(DEVPKG_VERSION).apk
DEVPKG_TMP_DIR := $(TMP_DIR)/devpkg-$(DEVPKG_NAME)
# The development packages of the build dependencies, those of one build
# variant if it is one
DEVPKG_DEPENDS = $(strip $(if $(BUILD_VARIANT), \
	$(Source/$(DEVPKG_SRCNAME)/$(BUILD_VARIANT)/devdepends), \
	$(Source/$(DEVPKG_SRCNAME)/devdepends)))
DEVPKG_SDK_MARKER := openwrt-sdk-staging
DEVPKG_STAGING_PLACEHOLDER := @OPENWRT_STAGING_DIR@
DEVPKG_TOPDIR_PLACEHOLDER := @OPENWRT_TOPDIR@
DEVPKG_PROVIDES = $(strip \
	$(if $(BUILD_VARIANT),$(DEVPKG_SRCNAME)-dev=$(DEVPKG_VERSION)) \
	$(foreach name,$(PKG_DEV_PROVIDES),$(name)=$(DEVPKG_VERSION)))
DEVPKG_SDK_PROVIDES = $(strip \
	$(if $(BUILD_VARIANT),$(DEVPKG_SRCNAME)-dev-sdk=$(DEVPKG_VERSION)))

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
	  $(if $(CONFIG_SIGN_EACH_PACKAGE),$(if $(CONFIG_PKG_BUILD_SANDBOX),,--sign $(BUILD_KEY_APK_SEC)),) \
	  --output "$(3)"
endef

define Build/DevPackage
  $(DEVPKG_FILE) : export PATH=$$(TARGET_PATH_PKG)
  $(DEVPKG_FILE): $(STAMP_INSTALLED) $(INCLUDE_DIR)/package-dev.mk
	rm -rf $(DEVPKG_TMP_DIR)
	rm -f $(DEVPKG_DIR)/$(DEVPKG_NAME)-[0-9]*.apk $(DEVPKG_DIR)/$(DEVPKG_SDK_NAME)-[0-9]*.apk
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
		for file in $(PKG_INFO_DIR)/$$$$name.provides $(PKG_INFO_DIR)/$$$$name.version; do \
			[ ! -f "$$$$file" ] || \
				cp "$$$$file" $(DEVPKG_TMP_DIR)/sdk/$(patsubst $(STAGING_DIR)/%,%,$(PKG_INFO_DIR))/; \
		done; \
	done
	find $(DEVPKG_TMP_DIR)/target $(DEVPKG_TMP_DIR)/sdk -mindepth 1 -depth -type d -empty -delete
	$(call DevPackage/Relocate,$(DEVPKG_TMP_DIR)/target,$(DEVPKG_NAME))
	$(call DevPackage/Relocate,$(DEVPKG_TMP_DIR)/sdk,$(DEVPKG_SDK_NAME))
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
	replaces="$$$$(sed 's/=.*//' $(DEVPKG_TMP_DIR)/runtime | tr '\n' ' ')"; \
	if [ -n "$$$$(ls -A $(DEVPKG_TMP_DIR)/sdk)" ]; then \
		$(call DevPackage/Pack,$(DEVPKG_TMP_DIR)/sdk,$(DEVPKG_SDK_NAME),$(DEVPKG_SDK_FILE), \
			Development files of $(PKG_NAME)$(if $(BUILD_VARIANT), ($(BUILD_VARIANT))) for the SDK, \
			$(DEVPKG_NAME)=$(DEVPKG_VERSION),$(DEVPKG_SDK_PROVIDES), \
			--info "install-if:$(DEVPKG_NAME)=$(DEVPKG_VERSION) $(DEVPKG_SDK_MARKER)" \
			$$$${replaces:+--info "replaces:$$$$replaces"}); \
	fi
	rm -rf $(DEVPKG_TMP_DIR)

  $(_pkg_target)compile: $(DEVPKG_FILE)
endef

# Building in the SDK with development packages
#
# With CONFIG_SDK_DEVPKGS the SDK does not build the packages a package
# depends on that have development packages (package/Makefile drops these
# build dependencies), it installs their development packages,
# Source/<source>/devdepends, and what these depend on from
# CONFIG_SDK_DEVPKGS_REPOS to $(STAGING_DIR). A repository is the URL or the
# directory of a packages.adb, a relative directory is relative to $(TOPDIR).
# Without any, the repositories of this release on $(VERSION_REPO) are used.
#
# This happens while the Makefile of the package is read, as it uses what is
# installed ($(PKG_INFO_DIR)/*.version for ABI versions): the stamp is an
# included makefile, so make creates it, then reads the Makefile again.

ifneq ($(CONFIG_SDK_DEVPKGS),)
  ifeq ($(origin VERSION_REPO),undefined)
    include $(INCLUDE_DIR)/version.mk
  endif
endif

DEVPKG_SDK_REPOS_DEFAULT = \
	$(VERSION_REPO)/targets/$(BOARD)/$(SUBTARGET)/packages \
	$(foreach feed,$(sort base $(FEEDS_AVAILABLE)),$(VERSION_REPO)/packages/$(ARCH_PACKAGES)/$(feed))
DEVPKG_SDK_REPOS = $(strip $(or \
	$(foreach repo,$(call qstrip,$(CONFIG_SDK_DEVPKGS_REPOS)), \
		$(if $(or $(findstring ://,$(repo)),$(filter /%,$(repo))),$(repo),$(TOPDIR)/$(repo))), \
	$(DEVPKG_SDK_REPOS_DEFAULT)))
DEVPKG_SDK_KEYS = $(call qstrip,$(CONFIG_SDK_DEVPKGS_KEYS))
DEVPKG_SDK_STAMP = $(STAGING_DIR)/stamp/.$(DEVPKG_SRCNAME)$(if $(BUILD_VARIANT),.$(BUILD_VARIANT))_devdeps_$(shell \
	echo '$(DEVPKG_DEPENDS) $(DEVPKG_SDK_REPOS)' | $(MKHASH) md5 | cut -c1-8)

ifneq ($(CONFIG_SDK_DEVPKGS),)
ifeq ($(DUMP),)
ifneq ($(filter prepare configure compile,$(MAKECMDGOALS)),)
$(DEVPKG_SDK_STAMP):
	$(call locked, \
		APK=$(STAGING_DIR_HOST)/bin/apk ARCH=$(ARCH_PACKAGES) \
		$(if $(DEVPKG_SDK_KEYS),KEYS_DIR=$(if $(filter /%,$(DEVPKG_SDK_KEYS)),$(DEVPKG_SDK_KEYS),$(TOPDIR)/$(DEVPKG_SDK_KEYS))) \
		$(SCRIPT_DIR)/devpkg-install.sh $(STAGING_DIR) $(TOPDIR) \
			$(DEVPKG_SDK_REPOS) -- $(DEVPKG_DEPENDS), \
		devpkg-install)
	mkdir -p $(STAGING_DIR)/stamp
	touch $@

include $(DEVPKG_SDK_STAMP)
endif
endif
endif
