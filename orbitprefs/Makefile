TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = OrbitPrefs
OrbitPrefs_FILES = OrbRootListController.m
OrbitPrefs_INSTALL_PATH = /Library/PreferenceBundles
OrbitPrefs_FRAMEWORKS = UIKit UniformTypeIdentifiers
OrbitPrefs_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/bundle.mk
