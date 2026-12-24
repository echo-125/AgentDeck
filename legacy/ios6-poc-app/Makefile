# VoiceMic PoC — Theos application makefile (iOS 6.1.3 / armv7)
export THEOS ?= $(HOME)/theos

TARGET := iphone:clang:6.1:6.0
ARCHS := armv7

TARGET_CODESIGN_FLAGS := -Hsha1 -S
THEOS_PLATFORM_DEB_COMPRESSION_TYPE := gzip
_THEOS_PLATFORM_DPKG_DEB := ./scripts/deb_pack.sh
THEOS_PACKAGE_DIR := $(abspath $(CURDIR)/../packages)

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = VoiceMicPoC
VoiceMicPoC_INSTALL_PATH = /var/mobile/LegacyApps
VoiceMicPoC_FILES = src/main.m src/ADAppDelegate.m src/ADRootViewController.m src/ADRecorder.m src/ADNetClient.m
VoiceMicPoC_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore AudioToolbox AVFoundation
VoiceMicPoC_CFLAGS = -fobjc-arc -I$(CURDIR)/src

include $(THEOS_MAKE_PATH)/application.mk

before-all::
	@test -f Resources/Icon.png || { echo "missing Resources/Icon.png; run python scripts/make_assets.py" >&2; exit 1; }
