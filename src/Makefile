# AUTO-GENERATED from app.manifest.json by scripts/sync-manifest.ts.
TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

SUBPROJECTS += tls audio daemon tweak
include $(THEOS_MAKE_PATH)/aggregate.mk

APPLICATION_NAME = AirVoice7
AirVoice7_FILES = main.m
AirVoice7_RESOURCE_DIRS = ../Resources
AirVoice7_RESOURCE_FILES = Info.plist
AirVoice7_FRAMEWORKS = UIKit Foundation AudioToolbox
AirVoice7_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -Ishared -Wno-expansion-to-defined -Wno-deprecated-declarations
AirVoice7_LDFLAGS = -Wl,-no_encryption

include $(THEOS_MAKE_PATH)/application.mk
