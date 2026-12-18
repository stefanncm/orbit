TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = SpringBoard MobilePhone cameracaptured
# rootless or roothide (the workflow builds both)
THEOS_PACKAGE_SCHEME ?= roothide

include $(THEOS)/makefiles/common.mk

ORBIT_VERSION := $(shell grep '^Version:' control | cut -d' ' -f2)

TWEAK_NAME = Orbit OrbitCamera OrbitWeb
Orbit_FILES = Tweak.m
Orbit_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -DORBIT_VERSION=\"$(ORBIT_VERSION)\"
Orbit_FRAMEWORKS = UIKit Foundation AudioToolbox

OrbitCamera_FILES = Camera.m
OrbitCamera_CFLAGS = -fobjc-arc
OrbitCamera_FRAMEWORKS = Foundation AudioToolbox

# Web ads' sound: WebKit's own processes (no UIKit there, so Orbit.dylib doesn't load)
OrbitWeb_FILES = WebAudio.m
OrbitWeb_CFLAGS = -fobjc-arc
OrbitWeb_FRAMEWORKS = Foundation

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += orbitprefs orbithelper
include $(THEOS_MAKE_PATH)/aggregate.mk
