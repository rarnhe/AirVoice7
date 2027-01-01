# AUTO-GENERATED from app.manifest.json by scripts/sync-manifest.ts.
TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AirVoiceTweak
# Keep the session owner under ARC. Synchronous helpers use borrowed objects
# or explicit ownership to keep the arm64 text segment within one page.
AVResult.m_CFLAGS = -fno-objc-arc -fobjc-weak
Tweak.m_CFLAGS = -fno-objc-arc
AVIconToggle.m_CFLAGS = -fno-objc-arc
../shared/AVIPC.m_CFLAGS = -fno-objc-arc
AirVoiceTweak_FILES = Tweak.m AVIconToggle.m AVDictationHook.m AVResult.m ../shared/AVIPC.m
AirVoiceTweak_FRAMEWORKS = UIKit Foundation AudioToolbox CoreGraphics
AirVoiceTweak_CFLAGS = -Oz -flto -fvisibility=hidden -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -I../shared -Wno-expansion-to-defined -Wno-deprecated-declarations
AirVoiceTweak_LDFLAGS = -Wl,-dead_strip -Wl,-rename_section,__TEXT,__cstring,__DATA,__av_strings -Wl,-no_encryption -flto -Wl,-object_path_lto,$(CURDIR)/AirVoiceTweak.lto.o -Wl,-rename_section,__TEXT,__objc_methname,__DATA,__objc_methname -Wl,-no_compact_unwind

include $(THEOS_MAKE_PATH)/tweak.mk
