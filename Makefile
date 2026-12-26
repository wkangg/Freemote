ifeq ($(SIDELOADED),1)
MODULES = jailed
endif

# Twitch 31.x needs iOS 16.4
TARGET := iphone:clang:latest:16.4
INSTALL_TARGET_PROCESSES = Twitch

ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = Freemote

# Tag the control file's version with the commit, e.g. 1.0.0+d1311b9 (used for both the deb and the IPA)
# -dirty when the tweak's sources have uncommitted changes, so tools/check.py doesn't take the build for HEAD
GIT_COMMIT := $(shell git rev-parse --short=7 HEAD 2>/dev/null)$(shell git rev-parse --git-dir >/dev/null 2>&1 && { s=$$(git status --porcelain -uall -- src Makefile 2>/dev/null) && test -z "$$s" || echo -dirty; })
PACKAGE_VERSION := $(shell grep -i '^Version:' control | cut -d' ' -f2)$(if $(GIT_COMMIT),+$(GIT_COMMIT))
# Theos doesn't rebuild objects when only CFLAGS change, so FREEMOTE_VERSION (the commit tools/check.py reads) would stay
# whatever the files that hold it were last built with. Rebuild everything when it changes (not in a dry run, make -n,
# or make -q; the stamp is only written once the old objects are gone).
ifeq (,$(findstring n,$(firstword -$(MAKEFLAGS)))$(findstring q,$(firstword -$(MAKEFLAGS))))
STAMP_ERROR := $(shell mkdir -p .theos && if [ "$$(cat .theos/freemote-version 2>/dev/null)" != '$(PACKAGE_VERSION)' ]; then rm -rf .theos/obj && printf '%s' '$(PACKAGE_VERSION)' > .theos/freemote-version || echo failed; fi)
ifneq (,$(STAMP_ERROR))
$(error couldn't clear .theos/obj for version $(PACKAGE_VERSION))
endif
endif

Freemote_FILES = $(wildcard src/*.x src/*/*.x src/*.m src/*/*.m)
Freemote_CFLAGS = -fobjc-arc -Isrc -DFREEMOTE_VERSION='"$(PACKAGE_VERSION)"'
Freemote_FRAMEWORKS = UIKit QuartzCore
Freemote_LOGOS_DEFAULT_GENERATOR = internal
ifeq ($(SIDELOADED),1)
  CODESIGN_IPA = 0
endif

include $(THEOS_MAKE_PATH)/tweak.mk

# FMReactNativePatch.m embeds the JS with .incbin, which the compiler's dependency files don't list. Touching it rebuilds it.
src/Emotes/FMReactNativePatch.m: src/Emotes/FMReactNativePatch.js
	touch $@
