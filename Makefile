export TARGET = iphone:clang:latest:14.0
export ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = NAPOESP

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

NAPOESP_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-variable
NAPOESP_FRAMEWORKS = Foundation UIKit CoreGraphics CoreText QuartzCore IOKit
NAPOOBJC_LIBRARIES = substrate
NAPOESP_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 FreeFire || true"
