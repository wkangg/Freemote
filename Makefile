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
GIT_COMMIT := $(shell git rev-parse --short HEAD 2>/dev/null)$(shell git rev-parse --git-dir >/dev/null 2>&1 && { s=$$(git status --porcelain -uall -- src Makefile 2>/dev/null) && test -z "$$s" || echo -dirty; })
PACKAGE_VERSION := $(shell grep -i '^Version:' control | cut -d' ' -f2)$(if $(GIT_COMMIT),+$(GIT_COMMIT))

Freemote_FILES = $(wildcard src/*.x src/*/*.x src/*.m src/*/*.m)
Freemote_CFLAGS = -fobjc-arc -Isrc -DFREEMOTE_VERSION='"$(PACKAGE_VERSION)"'
Freemote_FRAMEWORKS = UIKit
Freemote_LOGOS_DEFAULT_GENERATOR = internal
ifeq ($(SIDELOADED),1)
  CODESIGN_IPA = 0
endif

include $(THEOS_MAKE_PATH)/tweak.mk
