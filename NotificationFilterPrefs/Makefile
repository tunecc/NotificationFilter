MODULE_CACHE_DIR = $(THEOS_OBJ_DIR)/ModuleCache.noindex

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
ARCHS = arm64e
else
ARCHS = arm64 arm64e
endif

include $(THEOS_MAKE_PATH)/common.mk

BUNDLE_NAME = NotificationFilterPrefs

NotificationFilterPrefs_FILES = \
	NFPLocalization.m \
	NFPRootListController.m \
	NFPAppInfoProvider.m \
	NFPGlobalRulesController.m \
	NFPAppRulesListController.m \
	NFPPerAppRulesController.m \
	NFPMultilineRulesEditorController.m \
	NFPRuleCardCell.m \
	NFPRuleTextEditorController.m \
	NFPRulesListEditorController.m \
	NFPNotificationRuleScannerController.m \
	NFPGlobalNotificationScanController.m \
	NFPNotificationRuleTokenBuilder.m \
	NFPNotificationRuleTokenPickerController.m \
	NFPNotificationHistoryClient.m \
	NFPJSONImportController.m \
	NFPImportExportController.m \
	NFPImportExportPayload.m \
	NFPAppRulesExportPickerController.m \
	NFPLogsListController.m \
	NFPLogDetailController.m \
	../Shared/NFPreferences.m \
	../Shared/NFLogStore.m \
	../Shared/NFNotificationHistoryBridge.m

NotificationFilterPrefs_FRAMEWORKS = UIKit Foundation MobileCoreServices
NotificationFilterPrefs_INSTALL_PATH = /Library/PreferenceBundles
NotificationFilterPrefs_CFLAGS = -fobjc-arc -fmodules-cache-path=$(MODULE_CACHE_DIR) -Wno-error=deprecated-declarations
ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
NotificationFilterPrefs_LIBRARIES = roothide
endif
NotificationFilterPrefs_LDFLAGS = -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk
