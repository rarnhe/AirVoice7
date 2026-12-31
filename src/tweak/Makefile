# AUTO-GENERATED from app.manifest.json by scripts/sync-manifest.ts.
TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AirVoiceTweak
AirVoiceTweak_FILES = Tweak.m AVIconToggle.m AVDictationHook.m AVSound.m ../shared/AVIPC.m
AirVoiceTweak_FRAMEWORKS = UIKit Foundation AudioToolbox CoreGraphics
AirVoiceTweak_CFLAGS = -Oz -fvisibility=hidden -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -I../shared -Wno-expansion-to-defined -Wno-deprecated-declarations
AirVoiceTweak_LDFLAGS = -Wl,-dead_strip -Wl,-rename_section,__TEXT,__cstring,__DATA,__av_strings -Wl,-no_encryption

include $(THEOS_MAKE_PATH)/tweak.mk
