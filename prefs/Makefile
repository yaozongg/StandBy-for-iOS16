TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = StandByLitePrefs
StandByLitePrefs_FILES = SLRootListController.m
StandByLitePrefs_FRAMEWORKS = UIKit
StandByLitePrefs_PRIVATE_FRAMEWORKS = Preferences
StandByLitePrefs_INSTALL_PATH = /Library/PreferenceBundles
StandByLitePrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
