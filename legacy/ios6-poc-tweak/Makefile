# VoiceMic Step-1 SpringBoard tweak (iOS 6.1.3 / armv7)
export THEOS ?= $(HOME)/theos

TARGET := iphone:clang:6.1:6.0
ARCHS := armv7
TARGET_CODESIGN_FLAGS := -Hsha1 -S
THEOS_PLATFORM_DEB_COMPRESSION_TYPE := gzip
_THEOS_PLATFORM_DPKG_DEB := ./scripts/deb_pack.sh
THEOS_PACKAGE_DIR := $(abspath $(CURDIR)/../packages)

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = VoiceMicHomeKey
VoiceMicHomeKey_FILES = Tweak.xm
VoiceMicHomeKey_FRAMEWORKS = Foundation UIKit AudioToolbox
VoiceMicHomeKey_LIBRARIES = substrate
VoiceMicHomeKey_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk

