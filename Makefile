TARGET = iphone:clang:16.5:15.0
# Release 构建：关调试、去掉调试符号与探针
DEBUG = 0
FINALPACKAGE = 1
# 只注入系统 UIKit，单切片 arm64e 即可
ARCHS = arm64e

# 想恢复原包那种 fat 双切片，把上一行换成：
# ARCHS = arm64 arm64e

INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = OledKeyboard

OledKeyboard_FILES = Tweak.m
# ARC + 允许 iOS 15 起标记 deprecated 的老 API（运行时依然有效，Theos 默认 -Werror 会当错误）
OledKeyboard_CFLAGS = -Os -fobjc-arc -Wno-deprecated-declarations
OledKeyboard_LDFLAGS = -dead_strip

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard"
