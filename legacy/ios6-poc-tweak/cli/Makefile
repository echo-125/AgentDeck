# vm_notify CLI (Darwin notifications for VoiceMic PoC)
export THEOS ?= $(HOME)/theos
TARGET := iphone:clang:6.1:6.0
ARCHS := armv7
TARGET_CODESIGN_FLAGS := -Hsha1 -S
THEOS_PLATFORM_DEB_COMPRESSION_TYPE := gzip
_THEOS_PLATFORM_DPKG_DEB := ./scripts/deb_pack.sh
THEOS_PACKAGE_DIR := $(abspath $(CURDIR)/../../packages)
include $(THEOS)/makefiles/common.mk
TOOL_NAME = vm_notify
vm_notify_INSTALL_PATH = /usr/bin
vm_notify_INSTALL_PATH = /usr/bin
vm_notify_FILES = vm_notify.m
vm_notify_FRAMEWORKS = Foundation
vm_notify_CFLAGS = -fobjc-arc
include $(THEOS_MAKE_PATH)/tool.mk
