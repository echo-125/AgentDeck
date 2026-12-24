# AgentDeck Step-1 read-only probe. Build with Theos in WSL:
#   make clean package FINALPACKAGE=1
export THEOS ?= $(HOME)/theos

TARGET := iphone:clang:6.1:6.0
ARCHS := armv7
TARGET_CODESIGN_FLAGS := -Hsha1 -S
THEOS_PLATFORM_DEB_COMPRESSION_TYPE := gzip
_THEOS_PLATFORM_DPKG_DEB := ./scripts/deb_pack.sh

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ADStep1Probe
ADStep1Probe_FILES = Probe.m
ADStep1Probe_FRAMEWORKS = Foundation UIKit
ADStep1Probe_LIBRARIES = substrate
ADStep1Probe_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk
