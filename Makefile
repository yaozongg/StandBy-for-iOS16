TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
# RootHide 越狱：文件按无前缀路径打包，control 里架构为 iphoneos-arm64e
INSTALL_TARGET_PROCESSES = SpringBoard Preferences

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = StandByLite
StandByLite_FILES = Tweak.x SettingsEntry.x
StandByLite_CFLAGS = -fobjc-arc -Wno-arc-performSelector-leaks -Wno-deprecated-declarations
StandByLite_LOGOS_DEFAULT_GENERATOR = internal
StandByLite_FRAMEWORKS = UIKit CoreMotion AVFoundation

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
