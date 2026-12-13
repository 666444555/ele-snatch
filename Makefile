TARGET = iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = EleSnatch
EleSnatch_FILES = Snatch.m
EleSnatch_CFLAGS = -fobjc-arc
EleSnatch_FRAMEWORKS = UIKit Foundation
include $(THEOS)/makefiles/library.mk
