MODULE_CACHE_DIR = $(THEOS_OBJ_DIR)/ModuleCache.noindex

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
ARCHS = arm64e
else
ARCHS = arm64 arm64e
endif

include $(THEOS_MAKE_PATH)/common.mk

TWEAK_NAME = NotificationFilter

NotificationFilter_FILES = \
	Tweak.xm \
	NFNotificationRecord.m \
	NFRuleEngine.m \
	../Shared/NFPreferences.m \
	../Shared/NFLogStore.m \
	../Shared/NFNotificationHistoryBridge.m

NotificationFilter_CFLAGS = -fobjc-arc -fmodules-cache-path=$(MODULE_CACHE_DIR)
NotificationFilter_FRAMEWORKS = Foundation
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
NotificationFilter_LIBRARIES = roothide
endif

include $(THEOS_MAKE_PATH)/tweak.mk
