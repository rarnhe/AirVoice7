# AUTO-GENERATED from app.manifest.json by scripts/sync-manifest.ts.
# IMPORTANT: LaunchDaemon MUST NOT link UIKit.
TARGET := iphone:clang:11.4:7.0
ARCHS := arm64

include $(THEOS)/makefiles/common.mk

TOOL_NAME = airvoice7d
airvoice7d_FILES = main.m
airvoice7d_FRAMEWORKS = Foundation JavaScriptCore AudioToolbox AVFoundation Security
airvoice7d_CFLAGS = -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -I../includes -I../tls -I../audio -Wno-expansion-to-defined -Wno-deprecated-declarations
airvoice7d_LDFLAGS = -Wl,-dead_strip -Wl,-no_encryption -L../audio/build -L../tls/build -lairvoice_audio -lairvoice_tls -lmbedtls -lmbedx509 -lmbedcrypto
airvoice7d_CODESIGN_FLAGS = -Sentitlements.plist

include $(THEOS_MAKE_PATH)/tool.mk
