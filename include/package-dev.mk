# SPDX-License-Identifier: GPL-2.0-only
#
# Development packages
#
# A development package holds everything a source package stages for other
# packages to build against: the result of its Build/InstallDev (headers,
# libraries, pkg-config files and *-config scripts), the information of its
# packages that packing a package depending on them needs, and the symbols
# of its kernel modules. Every source package has one. Its paths are
# relative to $(STAGING_DIR), which matches the root of a device, so it is
# installed to an SDK with "apk add --root $(STAGING_DIR)" and to a device
# with "apk add". It depends on the development packages of all target
# sources the source package needs to build (see src_dev_depends in
# scripts/package-metadata.pl).
#
# Files that a package of the same source ships, like the shared libraries,
# are not at their path in <source>-dev, and that package is a dependency
# instead, so both can be installed on a device. apk would remove such a
# file with the development package. The SDK needs more than a device, and
# <source>-dev holds it below $(DEVPKG_SDK_DIR), as a tree to copy over
# $(STAGING_DIR): the unstripped copies of these files, as the linker cannot
# use sstripped libraries, the files staged below $(STAGING_DIR)/host, tools
# that run on the build host, and the $(PKG_INFO_DIR) files of the packages
# (provided libraries, ABI version) that packing the packages depending on
# them needs.
#
# Build variants use <source>-<variant>-dev, providing <source>-dev. No
# other package may use these names; PKG_DEV_PROVIDES adds more names, for
# example those of development packages it replaced. Development packages
# are stored in a repository of their own next to the repository of the
# packages of their source, <repository>-dev (base-dev, packages-dev, the
# packages-dev of a target), so that a device and the image build do not
# see them. To install one, add both repositories.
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
# Build/InstallDev for $(STAGING_DIR_IMAGE) only, their packages cannot be
# reused, as the images are not in a package.
DEVPKG_INSTALLDEV = $(value Build/InstallDev) \
	$(foreach var,$(filter Build/InstallDev/%,$(.VARIABLES)), \
		$(if $(findstring $(var),$(value Build/InstallDev)),$(value $(var))))
DEVPKG_STAGES = $(if $(strip \
	$(if $(findstring $$(CMAKE_INSTALL),$(value Build/InstallDev)), \
		$(CMAKE_INSTALL), \
		$(or $(findstring $$(1),$(DEVPKG_INSTALLDEV)),$(findstring $$(2),$(DEVPKG_INSTALLDEV))))),1)

DEVPKG_SRCNAME := $(PKG_DIR_NAME)
DEVPKG_NAME := $(DEVPKG_SRCNAME)$(if $(BUILD_VARIANT),-$(BUILD_VARIANT))-dev
DEVPKG_SDK_DIR := usr/share/devpkg/sdk/$(DEVPKG_NAME)
# PKG_DEV_VERSION is the version of a source package without PKG_VERSION and
# PKG_RELEASE, for example of package/kernel/linux, or of one whose
# PKG_VERSION is not a valid apk version.
DEVPKG_VERSION = $(or $(PKG_DEV_VERSION),$(if $(PKG_VERSION),$(PKG_VERSION)$(if $(PKG_RELEASE),-r$(PKG_RELEASE)),$(PKG_RELEASE)))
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

# The private sandbox (scripts/sandbox-run.sh) builds in copies of the
# directories of the tree at other paths, and DEVPKG_PATH_MAP holds the
# words <copy>=<real path>. A development package holds the real paths, so
# that it is the same for every build.
DEVPKG_PATH_SED = $(foreach pair,$(DEVPKG_PATH_MAP),s|$(subst =,|,$(pair))|g;)
DEVPKG_REAL_STAGING_DIR = $(or $(strip $(foreach pair,$(DEVPKG_PATH_MAP), \
	$(if $(filter $(firstword $(subst =, ,$(pair))),$(STAGING_DIR)),$(lastword $(subst =, ,$(pair)))))),$(STAGING_DIR))

# 1: tree, 2: package name
define DevPackage/Relocate
	(cd $(1) && \
		grep -rlIF -e '$(TOPDIR)' . | sed 's|^\./||' | sort \
	) > $(DEVPKG_TMP_DIR)/$(2).relocate
	while read -r file; do \
		$(SED) '$(DEVPKG_PATH_SED) s|$(DEVPKG_REAL_STAGING_DIR)|$(DEVPKG_STAGING_PLACEHOLDER)|g; s|$(TOPDIR)|$(DEVPKG_TOPDIR_PLACEHOLDER)|g' \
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
	$(call DevPackage/InputHash,$(2),$(DEVPKG_VERSION))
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
		if [ -f $(PKG_SYMVERS_DIR)/$(PKG_NAME).symvers ]; then \
			mkdir -p $(DEVPKG_TMP_DIR)/sdk/symvers; \
			cp $(PKG_SYMVERS_DIR)/$(PKG_NAME).symvers $(DEVPKG_TMP_DIR)/sdk/symvers/; \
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

# Repositories of prebuilt packages

# version.mk has the default, $(VERSION_REPO). It adds its options to
# PKG_CONFIG_DEPENDS, which would rebuild a package if they change: keep
# that of the package.
ifneq ($(CONFIG_SDK_DEVPKGS)$(CONFIG_DEVPKGS_REUSE),)
  ifeq ($(origin VERSION_REPO),undefined)
    DEVPKG_PKG_CONFIG_DEPENDS := $(value PKG_CONFIG_DEPENDS)
    include $(INCLUDE_DIR)/version.mk
    $(eval PKG_CONFIG_DEPENDS = $(DEVPKG_PKG_CONFIG_DEPENDS))
  endif
endif

DEVPKG_REPOS_DEFAULT = \
	$(foreach r,$(VERSION_REPO)/targets/$(BOARD)/$(SUBTARGET)/packages \
		$(foreach feed,$(sort base $(FEEDS_AVAILABLE)),$(VERSION_REPO)/packages/$(ARCH_PACKAGES)/$(feed)), \
		$(r) $(r)-dev)
# 1: repositories (config string): URLs or directories of a packages.adb,
# a relative directory is relative to $(TOPDIR). Without any, the
# repositories of this release on $(VERSION_REPO).
devpkg_repos = $(strip $(or \
	$(foreach repo,$(call qstrip,$(1)), \
		$(if $(or $(findstring ://,$(repo)),$(filter /%,$(repo))),$(repo),$(TOPDIR)/$(repo))), \
	$(DEVPKG_REPOS_DEFAULT)))
# 1: directory of the keys of the repositories (config string)
devpkg_keys = $(foreach dir,$(call qstrip,$(1)),KEYS_DIR=$(if $(filter /%,$(dir)),$(dir),$(TOPDIR)/$(dir)))

# Input and interface hashes
#
# The input hash of a source package covers what its build depends on (see
# scripts/devpkg-hash.sh): its directory, the makefiles of the build system
# it reads, the sources of the toolchain and tools/, the directories of the
# packages whose host builds it needs, the options of .config that change
# every package, its PKG_CONFIG_DEPENDS, for kernel modules the kernel, and
# the interface hashes of its build dependencies.
# Only the package index states it (scripts/devpkg-index.sh), so that a package
# stays the same if a new input gives the same result.
#
# The interface hash covers what a source stages for other packages, as far
# as it changes their build: of a shared library its symbols, not its code.
# A change of a library that keeps its interface does not change the input
# hash of the packages that use it. It is staged to
# $(DEVPKG_INPUT_DIR)/<development package name>, so it is part of the
# development package.

DEVPKG_INPUT_DIR := usr/share/devpkg/input/$(DEVPKG_SRCNAME)
# The package uses the version of the build (base-files): version.mk and
# its values. Without, version.mk is left out, it holds the revision in an
# SDK and this file includes it for the repositories.
DEVPKG_USES_VERSION = $(shell grep -qF 'version.mk' $(CURDIR)/Makefile && echo 1)
# What the input hash was computed from, to see why packages differ.
DEVPKG_INPUT_LOG = $(BUILD_DIR)/.devpkg-reuse/$(DEVPKG_SRCNAME)$(if $(BUILD_VARIANT),.$(BUILD_VARIANT)).input
DEVPKG_INPUT_HASH = $(eval DEVPKG_INPUT_HASH := $(shell \
	mkdir -p $(dir $(DEVPKG_INPUT_LOG)) && DEVPKG_INPUT_LOG=$(DEVPKG_INPUT_LOG) \
	$(SCRIPT_DIR)/devpkg-hash.sh input $(TOPDIR) $(CURDIR) $(STAGING_DIR) \
		-s $(DEVPKG_SRCNAME) \
		$(foreach file,$(sort $(filter-out $(if $(DEVPKG_USES_VERSION),,%/version.mk), \
			$(filter $(INCLUDE_DIR)/% $(TOPDIR)/rules.mk,$(abspath $(MAKEFILE_LIST))))),-f $(file)) \
		$(if $(DEVPKG_USES_VERSION),-x '$(subst ',,$(foreach var,$(sort $(filter VERSION_%,$(.VARIABLES))),$(var)=$($(var))))') \
		$(foreach sym,$(filter CONFIG_%,$(PKG_CONFIG_DEPENDS)),-c $(sym)) \
		$(foreach dep,$(patsubst %-dev,%,$(DEVPKG_DEPENDS)),-d $(dep)) \
		-x 'variant=$(BUILD_VARIANT)' \
		$(if $(filter %/kernel.mk,$(MAKEFILE_LIST)), \
			-x 'kernel=$(LINUX_VERSION)~$(LINUX_VERMAGIC)' -x 'target=$(BOARD)/$(SUBTARGET)')))$(DEVPKG_INPUT_HASH)

# 1: apk name, 2: version
define DevPackage/InputHash
	echo '$(1) $(2) $(DEVPKG_INPUT_HASH)' > $(PKG_INFO_DIR)/$(1).input
endef

# A hook of Build/InstallDev. The hooks are joined to one line, so each one
# has to end its last command. 1: staging tree
define DevPackage/InterfaceHash
	mkdir -p $(1)/$(DEVPKG_INPUT_DIR) && \
	$(SCRIPT_DIR)/devpkg-hash.sh interface $(1) $(TARGET_CROSS) $(STAGING_DIR) $(TOPDIR) \
		> $(1)/$(DEVPKG_INPUT_DIR)/$(DEVPKG_NAME) || exit 1;
endef

ifneq ($(CONFIG_DEVPKGS),)
  Hooks/InstallDev/Post += DevPackage/InterfaceHash
endif

# Using prebuilt packages instead of building them
#
# With CONFIG_DEVPKGS_REUSE a source package is not built if the
# repositories CONFIG_DEVPKGS_REUSE_REPOS have its packages that are
# selected, and its development packages, with its input hash. Their files
# are used instead: Package/<name>/install unpacks the package and
# Build/InstallDev the development packages, Build/Prepare, Build/Configure,
# Build/Compile and Build/Install do nothing. All the rest, packing,
# checks and staging, is the same as in a build.
#
# Never used, so the package is built, if the build may hold more than the
# Makefile and its files: with USE_SOURCE_DIR or a git-src link or checkout
# (PKG_SKIP_DOWNLOAD), with QUILT, or if the build directory holds a build
# that did not use prebuilt packages, as it may have changes. Also not with
# PKG_NO_REUSE, not for the toolchain and the kernel, and not for sources
# that stage to $(STAGING_DIR_IMAGE), which development packages do not
# hold.
#
# The lookup happens while the Makefile is read, like the installation of
# development packages in the SDK: its result is an included makefile. In
# the sandbox, it happens in the download step, the one with network. The
# result stays until the build directory is cleaned, so that a package
# that the repositories get later is used after "make package/<name>/clean".

DEVPKG_REUSE_DIR = $(BUILD_DIR)/.devpkg-reuse/$(DEVPKG_SRCNAME)$(if $(BUILD_VARIANT),.$(BUILD_VARIANT))
DEVPKG_REUSE_STAMP = $(DEVPKG_REUSE_DIR).$(DEVPKG_INPUT_HASH).mk
DEVPKG_REUSE_MARK = $(PKG_BUILD_DIR)/.devpkg_reused
DEVPKG_REUSE_REPOS = $(call devpkg_repos,$(CONFIG_DEVPKGS_REUSE_REPOS))
# The packages of the toolchain and the kernel pack files of the toolchain
# and kernel builds, which are always local.
DEVPKG_REUSE_NEVER := toolchain linux
DEVPKG_REUSE_ALLOWED = $(if $(or \
	$(DUMP),$(QUILT),$(PKG_NO_REUSE),$(PKG_SKIP_DOWNLOAD),$(PKG_HOST_ONLY), \
	$(filter $(DEVPKG_REUSE_NEVER),$(DEVPKG_SRCNAME)), \
	$(if $(filter download prepare configure compile,$(MAKECMDGOALS)),,1), \
	$(findstring STAGING_DIR_IMAGE,$(DEVPKG_INSTALLDEV)), \
	$(and $(value Build/InstallDev),$(if $(DEVPKG_STAGES),,1)), \
	$(and $(wildcard $(PKG_BUILD_DIR)/.prepared*),$(if $(wildcard $(DEVPKG_REUSE_MARK)),,1))),,1)

# Called by BuildPackage for each package before its targets are defined,
# with $(eval). 1: package name
define DevPackage/Reuse
  ifeq ($$(DEVPKG_REUSE_CHECKED),)
    DEVPKG_REUSE_CHECKED := 1
    ifneq ($(DEVPKG_REUSE_ALLOWED),)
      $(DEVPKG_REUSE_STAMP):
	$(SCRIPT_DIR)/devpkg-reuse.sh clean $(DEVPKG_REUSE_DIR) $(PKG_BUILD_DIR)
	if APK=$(STAGING_DIR_HOST)/bin/apk ARCH=$(ARCH_PACKAGES) \
		$(call devpkg_keys,$(CONFIG_DEVPKGS_REUSE_KEYS)) \
		$(SCRIPT_DIR)/devpkg-reuse.sh fetch $(DEVPKG_REUSE_DIR) $(DEVPKG_INPUT_HASH) \
			$(DEVPKG_REUSE_REPOS) -- $$(DEVPKG_RUNTIME) \
			$(DEVPKG_NAME):$(DEVPKG_NAME)=$(DEVPKG_VERSION); then \
		echo 'DEVPKG_REUSE_HIT := 1' > $$@; \
	else \
		: > $$@; \
	fi

      include $(DEVPKG_REUSE_STAMP)

      ifneq ($$(DEVPKG_REUSE_HIT),)
        PKG_SKIP_DOWNLOAD := 1
        Build/Prepare = touch $(DEVPKG_REUSE_MARK)
        Build/Configure :=
        Build/Compile :=
        Build/Install :=
        Build/InstallDev = $(SCRIPT_DIR)/devpkg-reuse.sh stage $(DEVPKG_REUSE_DIR) $$(1) \
		$(STAGING_DIR) $(TOPDIR) $(DEVPKG_NAME)
        $(foreach hook,Prepare/Pre Prepare/Post Configure/Pre Configure/Post Compile/Pre Compile/Post Install/Post InstallDev/Pre,
          Hooks/$(hook) :=
        )
        Hooks/InstallDev/Post := DevPackage/InterfaceHash
      endif
    endif
  endif

  # A package without Package/<name>/install has no files.
  ifneq ($$(DEVPKG_REUSE_HIT),)
    ifdef Package/$(1)/install
      define Package/$(1)/install
	$(SCRIPT_DIR)/devpkg-reuse.sh install $(DEVPKG_REUSE_DIR)/$(1) $$(1) $(1)
      endef
    endif
  endif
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
#
# With CONFIG_PKG_BUILD_SANDBOX the sandbox takes the development packages
# from these repositories instead, and each build gets those of its own
# dependencies (devpkgs_fetch in scripts/sandbox-run.sh).

DEVPKG_SDK_REPOS = $(call devpkg_repos,$(CONFIG_SDK_DEVPKGS_REPOS))
DEVPKG_SDK_STAMP = $(STAGING_DIR)/stamp/.$(DEVPKG_SRCNAME)$(if $(BUILD_VARIANT),.$(BUILD_VARIANT))_devdeps_$(shell \
	echo '$(DEVPKG_DEPENDS) $(DEVPKG_SDK_REPOS)' | $(MKHASH) md5 | cut -c1-8)

# The sandbox takes the development packages to its own staging directory
# (scripts/sandbox-run.sh).
ifneq ($(CONFIG_SDK_DEVPKGS),)
ifeq ($(CONFIG_PKG_BUILD_SANDBOX),)
ifeq ($(DUMP),)
ifneq ($(filter prepare configure compile,$(MAKECMDGOALS)),)
$(DEVPKG_SDK_STAMP):
	$(call locked, \
		APK=$(STAGING_DIR_HOST)/bin/apk ARCH=$(ARCH_PACKAGES) \
		$(call devpkg_keys,$(CONFIG_SDK_DEVPKGS_KEYS)) \
		$(SCRIPT_DIR)/devpkg-install.sh $(STAGING_DIR) $(TOPDIR) \
			$(DEVPKG_SDK_REPOS) -- $(DEVPKG_DEPENDS), \
		devpkg-install)
	mkdir -p $(STAGING_DIR)/stamp
	touch $@

include $(DEVPKG_SDK_STAMP)
endif
endif
endif
endif
