export TARGET = iphone:clang:latest:14.0
export ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = NAPOESP

NAPOESP_FILES = \
    Sources/FFEntry.m \
    Sources/FFCore.mm \
    Sources/FFGame.mm \
    Sources/FFCheat.mm \
    Sources/FFOverlay.mm \
    Sources/FFTouch.mm

NAPOESP_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
NAPOESP_FRAMEWORKS = Foundation UIKit CoreGraphics CoreText QuartzCore
NAPOESP_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 FreeFire || true"
