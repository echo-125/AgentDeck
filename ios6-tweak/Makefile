# AgentDeck Home-key tweak (iOS 6.1.3 / armv7)
export THEOS ?= $(HOME)/theos

TARGET := iphone:clang:6.1:6.0
ARCHS := armv7
TARGET_CODESIGN_FLAGS := -Hsha1 -S
THEOS_PLATFORM_DEB_COMPRESSION_TYPE := gzip
_THEOS_PLATFORM_DPKG_DEB := ./scripts/deb_pack.sh
THEOS_PACKAGE_DIR := $(abspath $(CURDIR)/../packages)

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AgentDeckHomeKey
AgentDeckHomeKey_FILES = Tweak.xm
AgentDeckHomeKey_FRAMEWORKS = Foundation UIKit AudioToolbox CoreFoundation
AgentDeckHomeKey_LIBRARIES = substrate
AgentDeckHomeKey_CFLAGS = -fobjc-arc -Wall -Wextra -Wno-unused-parameter

include $(THEOS_MAKE_PATH)/tweak.mk
