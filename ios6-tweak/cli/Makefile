# ad_notify — Darwin notification helper for device checks (test tool)
export THEOS ?= $(HOME)/theos

TARGET := iphone:clang:6.1:6.0
ARCHS := armv7
TARGET_CODESIGN_FLAGS := -Hsha1 -S

include $(THEOS)/makefiles/common.mk

TOOL_NAME = ad_notify
ad_notify_FILES = ad_notify.m
ad_notify_FRAMEWORKS = Foundation
ad_notify_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tool.mk
