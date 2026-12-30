# AUTO-GENERATED from app.manifest.json by scripts/sync-manifest.ts.
TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AirVoiceTweak
AirVoiceTweak_FILES = Tweak.m
AirVoiceTweak_FRAMEWORKS = UIKit Foundation AudioToolbox CoreGraphics
AirVoiceTweak_CFLAGS = -Oz -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -I../daemon -Wno-expansion-to-defined -Wno-deprecated-declarations
AirVoiceTweak_LDFLAGS = -Wl,-dead_strip -Wl,-rename_section,__TEXT,__cstring,__DATA,__av_strings -Wl,-no_encryption

include $(THEOS_MAKE_PATH)/tweak.mk

APPLICATION_NAME = AirVoice7
AirVoice7_FILES = AirVoiceToggleApp.m
AirVoice7_RESOURCE_DIRS = ../Resource
AirVoice7_FRAMEWORKS = UIKit Foundation AudioToolbox
AirVoice7_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -I../daemon -Wno-expansion-to-defined -Wno-deprecated-declarations
AirVoice7_LDFLAGS = -Wl,-no_encryption

include $(THEOS_MAKE_PATH)/application.mk
