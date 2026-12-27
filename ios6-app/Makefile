# AgentDeck iOS 6 app (iOS 6.1.3 / armv7)
export THEOS ?= $(HOME)/theos

TARGET := iphone:clang:6.1:6.0
ARCHS := armv7

TARGET_CODESIGN_FLAGS := -Hsha1 -S
THEOS_PLATFORM_DEB_COMPRESSION_TYPE := gzip
_THEOS_PLATFORM_DPKG_DEB := ./scripts/deb_pack.sh
THEOS_PACKAGE_DIR := $(abspath $(CURDIR)/../packages)

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = AgentDeck
AgentDeck_INSTALL_PATH = /var/mobile/LegacyApps
AgentDeck_FILES = src/main.m src/ADAppDelegate.m src/ADRootViewController.m \
                  src/ADSettingsViewController.m src/ADRecorder.m src/ADNetClient.m \
                  src/ADSettings.m src/ADFeedbackManager.m src/ADTheme.m \
                  src/ADThemeManager.m src/ADThemedViews.m src/ADCancelHUDView.m
AgentDeck_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore AudioToolbox AVFoundation SystemConfiguration
AgentDeck_CFLAGS = -fobjc-arc -I$(CURDIR)/src -Wall -Wextra -Wno-unused-parameter

include $(THEOS_MAKE_PATH)/application.mk
