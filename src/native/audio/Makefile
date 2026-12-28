THEOS ?= $(HOME)/theos
UNAME_S := $(shell uname -s)

ifeq ($(UNAME_S),Darwin)
  SDK ?= $(shell xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)
  CC_BIN ?= $(shell xcrun --sdk iphoneos --find clang 2>/dev/null)
  AR_BIN ?= $(shell xcrun --sdk iphoneos --find ar 2>/dev/null)
  RANLIB_BIN ?= $(shell xcrun --sdk iphoneos --find ranlib 2>/dev/null)
else
  TOOLCHAIN_BIN := $(THEOS)/toolchain/linux/iphone/bin
  CC_BIN := $(if $(wildcard $(TOOLCHAIN_BIN)/clang),$(TOOLCHAIN_BIN)/clang,$(if $(TARGET_CC),$(TARGET_CC),clang))
  AR_BIN := $(if $(wildcard $(TOOLCHAIN_BIN)/ar),$(TOOLCHAIN_BIN)/ar,$(if $(wildcard $(TOOLCHAIN_BIN)/llvm-ar),$(TOOLCHAIN_BIN)/llvm-ar,ar))
  RANLIB_BIN := $(if $(wildcard $(TOOLCHAIN_BIN)/ranlib),$(TOOLCHAIN_BIN)/ranlib,ranlib)
  SDK ?= $(firstword $(wildcard $(THEOS)/sdks/iPhoneOS11.4.sdk $(THEOS)/sdks/iPhoneOS*.sdk $(abspath $(dir $(CC_BIN))/../../../sdks/iPhoneOS11.4.sdk)))
endif

BUILD_DIR := build
TARGET_LIB := $(BUILD_DIR)/libairvoice_audio.a
SRCS := AirVoiceAudioRecorder.m
OBJS := $(BUILD_DIR)/AirVoiceAudioRecorder.o

ifeq ($(UNAME_S),Darwin)
  TARGET_FLAGS := -arch arm64 -miphoneos-version-min=7.0
else
  TARGET_FLAGS := -target arm64-apple-ios7.0
endif

CFLAGS_COMMON := $(TARGET_FLAGS) -fobjc-arc -fno-objc-exceptions -fno-exceptions -fno-threadsafe-statics -Os -Wall -Wextra -Werror -Wno-unused-command-line-argument -Qunused-arguments -I../includes -I.
ifneq ($(strip $(SDK)),)
  CFLAGS_COMMON += -isysroot "$(SDK)"
endif

.PHONY: all internal-all clean internal-clean internal-stage internal-after-install internal-after-uninstall before-stage after-stage

all: $(TARGET_LIB)

internal-all: all

$(BUILD_DIR):
	@mkdir -p $(BUILD_DIR)

$(BUILD_DIR)/AirVoiceAudioRecorder.o: AirVoiceAudioRecorder.m AirVoiceAudioRecorder.h | $(BUILD_DIR)
	"$(CC_BIN)" $(CFLAGS_COMMON) -c "$<" -o "$@"

$(TARGET_LIB): $(OBJS)
	@rm -f "$@"
	"$(AR_BIN)" rcs "$@" $(OBJS)
	"$(RANLIB_BIN)" "$@"

clean:
	@rm -rf $(BUILD_DIR)

internal-clean: clean

internal-stage internal-after-install internal-after-uninstall before-stage after-stage:
	@true
