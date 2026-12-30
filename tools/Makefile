# SPDX-License-Identifier: GPL-2.0-only
#
# The host tools come from nix/tools.nix. OPENWRT_HOST_TOOLS names its output,
# "nix develop" sets it. This links the files of the output into
# $(STAGING_DIR_HOST), where packages add their own host programs.

curdir:=tools

NIX_HOST_TOOLS:=$(realpath $(OPENWRT_HOST_TOOLS))

$(curdir)/stamp-compile:=$(STAGING_DIR_HOST)/stamp/.tools_compile_$(firstword $(subst -,$(space),$(notdir $(NIX_HOST_TOOLS))))

ifndef DUMP_TARGET_DB
define PrepareStaging
	@for dir in $(1); do ( \
		$(if $(QUIET),,set -x;) \
		mkdir -p "$$dir"; \
		cd "$$dir"; \
		mkdir -p bin lib stamp usr/include usr/lib; \
	); done
endef

$(BIN_DIR):
	mkdir -p $@

$(STAGING_DIR)/.prepared: $(TMP_DIR)/.build
	$(call PrepareStaging,$(STAGING_DIR))
	mkdir -p $(BUILD_DIR)/stamp
	touch $@

$(STAGING_DIR_HOST)/.prepared: $(TMP_DIR)/.build
	$(call PrepareStaging,$(STAGING_DIR_HOST))
	mkdir -p $(BUILD_DIR_HOST)/stamp $(STAGING_DIR_HOST)/include/sys
	$(INSTALL_DATA) $(TOPDIR)/tools/include/*.h $(STAGING_DIR_HOST)/include/
	$(INSTALL_DATA) $(TOPDIR)/tools/include/sys/*.h $(STAGING_DIR_HOST)/include/sys/
	ln -snf lib $(STAGING_DIR_HOST)/lib64
	touch $@

# Links to files only, never to directories: a package that installs into a
# linked directory would write to the Nix store.
$($(curdir)/stamp-compile): $(TMP_DIR)/.build $(STAGING_DIR)/.prepared $(STAGING_DIR_HOST)/.prepared $(BIN_DIR)
	@[ -n "$(NIX_HOST_TOOLS)" ] || { \
		echo 'OPENWRT_HOST_TOOLS is not set or does not exist, run make in "nix develop".' >&2; \
		exit 1; \
	}
	cp -rsL --remove-destination --no-preserve=mode $(NIX_HOST_TOOLS)/. $(STAGING_DIR_HOST)/
	touch $@
endif

$(curdir)/compile $(curdir)/install $(curdir)/prepare: $($(curdir)/stamp-compile)
$(curdir)/download $(curdir)/check $(curdir)/prereq $(curdir)/clean $(curdir)/refresh $(curdir)/update: ;
