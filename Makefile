export TARGET = iphone:clang:latest:14.0
export ARCHS = arm64

include $(THEOS)/makefiles/common.mk

APPLICATION_NAME = NAPOESP

NAPOESP_FILES = \
    Sources/FFEntry.m \
    Sources/FFCore.mm \
    Sources/FFMemory.mm \
    Sources/FFGame.mm \
    Sources/FFGameReader.mm \
    Sources/FFCheat.mm \
    Sources/FFAim.mm \
    Sources/FFOverlay.mm \
    Sources/FFTouch.mm \
    Sources/FFMenu.mm \
    Sources/FFConfig.mm \
    Sources/FFAntiDetect.mm

NAPOESP_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable -Wno-unused-function
NAPOESP_FRAMEWORKS = Foundation UIKit CoreGraphics CoreText QuartzCore IOKit CoreLocation
NAPOESP_LIBRARIES =

NAPOESP_INSTALL_PATH = /Applications

# Bundle Info.plist
NAPOESP_BUNDLE_NAME = NAPOESP
NAPOESP_BUNDLE_IDENTIFIER = com.napo.esp.re

include $(THEOS_MAKE_PATH)/application.mk
