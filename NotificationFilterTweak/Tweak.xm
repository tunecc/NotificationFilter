#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <string.h>
#import <BulletinBoard/BulletinBoard.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "NFNotificationRecord.h"
#import "NFRuleEngine.h"
#import "../Shared/NFPreferences.h"
#import "../Shared/NFLogStore.h"
#import "../Shared/NFNotificationHistoryBridge.h"

static NSDictionary *NFCurrentPreferences = nil;
static dispatch_queue_t NFPreferencesQueue = nil;
static void *NFBBServerQueueSpecificKey = &NFBBServerQueueSpecificKey;
static dispatch_queue_t NFBlockedActionQueue = nil;
static NSMutableDictionary<NSString *, NSNumber *> *NFBlockedActionTimestamps = nil;
static dispatch_queue_t NFBlockedIdentityQueue = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *NFBlockedIdentityCache = nil;
static dispatch_queue_t NFNotificationHistoryQueue = nil;
static NSMutableDictionary<NSString *, NSDictionary *> *NFNotificationHistoryEntriesByKey = nil;
static NSMutableDictionary<NSString *, id> *NFNotificationHistoryDataProviders = nil;
static __unsafe_unretained id NFCurrentBBServer = nil;
typedef void (*NFWithdrawByRecordIDFunction)(id dataProvider, NSString *recordID);
typedef void (*NFWithdrawByPublisherBulletinIDFunction)(id dataProvider, NSString *publisherBulletinID);
typedef void (^NFBooleanCompletionBlock)(BOOL value);
typedef void (^NFBooleanErrorCompletionBlock)(BOOL value, NSError *error);
typedef void (^NFBulletinCollectionCompletionBlock)(id bulletins);
static void NFAttemptDeleteFilteredBulletin(id server,
                                            id bulletin,
                                            NFNotificationRecord *record,
                                            NFMatchResult *result);
static void NFClearTransientBlockedCaches(void);
static void NFPerformSyncOrInlineOnBBServerQueue(dispatch_block_t block);
static void NFPerformAsyncOrInlineOnBBServerQueue(dispatch_block_t block);
static BOOL NFDataProviderSupportsAsyncBulletinFetch(id dataProvider);
static void NFFetchBulletinsFromDataProvider(id dataProvider,
                                             NSUInteger count,
                                             NFBulletinCollectionCompletionBlock completion);
static NSArray<NSDictionary *> *NFNotificationHistoryEntriesFromBulletins(id bulletins, NSString *bundleIdentifier);
static void NFReplaceNotificationHistoryMirrorEntriesForBundleIdentifier(NSString *bundleIdentifier,
                                                                         NSArray<NSDictionary *> *entries);
static void NFPersistNotificationHistoryMirrorEntriesLocked(void);
static NSArray<NSDictionary *> *NFNotificationHistoryMirrorEntriesForBundleIdentifier(NSString *bundleIdentifier, NSUInteger limit);

static NSDictionary *NFCopyPreferencesSnapshot(void) {
    __block NSDictionary *snapshot = nil;
    dispatch_sync(NFPreferencesQueue, ^{
        snapshot = NFCurrentPreferences ?: [NFPreferences defaultPreferences];
    });
    return snapshot;
}

static BOOL NFShouldDeleteFilteredNotifications(void) {
    return [NFCopyPreferencesSnapshot()[NFDeleteFilteredNotificationsKey] boolValue];
}

static void NFUpdatePreferencesSnapshot(NSDictionary *preferences) {
    dispatch_sync(NFPreferencesQueue, ^{
        NFCurrentPreferences = [preferences copy];
    });
}

static void NFReloadPreferences(void) {
    NFUpdatePreferencesSnapshot([NFPreferences loadPreferences]);
    NFClearTransientBlockedCaches();
}

static void NFPreferencesChangedCallback(CFNotificationCenterRef center,
                                         void *observer,
                                         CFStringRef name,
                                         const void *object,
                                         CFDictionaryRef userInfo) {
    NFReloadPreferences();
}

static NSMutableDictionary *NFBuildBlockedLogEntry(NFNotificationRecord *record, NFMatchResult *result) {
    if (!result.shouldBlock) {
        return nil;
    }

    NSMutableDictionary *logEntry = [[record dictionaryRepresentation] mutableCopy];
    if (result.matchedScope.length > 0) {
        logEntry[NFLogMatchedScopeKey] = result.matchedScope;
    }
    if (result.matchedMode.length > 0) {
        logEntry[NFLogMatchedModeKey] = result.matchedMode;
    }
    if (result.matchedPattern.length > 0) {
        logEntry[NFLogMatchedPatternKey] = result.matchedPattern;
    }

    return logEntry;
}

static BOOL NFShouldLogBlockedRecord(NFNotificationRecord *record) {
    NSDictionary *preferences = NFCopyPreferencesSnapshot();
    if (![NFPreferences loggingEnabledForPreferences:preferences]) {
        return NO;
    }
    return ![NFPreferences isLoggingDisabledForBundleIdentifier:record.bundleIdentifier
                                                   preferences:preferences];
}

static void NFAppendBlockedLog(NFNotificationRecord *record, NFMatchResult *result) {
    if (!result.shouldBlock) {
        return;
    }

    if (!NFShouldLogBlockedRecord(record)) {
        return;
    }

    NSMutableDictionary *logEntry = NFBuildBlockedLogEntry(record, result);
    [NFLogStore appendBlockedEntry:logEntry];
}

static id NFCallObject(id obj, NSString *selectorName) {
    SEL selector = NSSelectorFromString(selectorName);
    if (!obj || !selector || ![obj respondsToSelector:selector]) {
        return nil;
    }

    return ((id (*)(id, SEL))objc_msgSend)(obj, selector);
}

static NSString *NFNormalizedStringValue(id value) {
    if (!value) {
        return nil;
    }

    NSString *stringValue = nil;
    if ([value isKindOfClass:[NSString class]]) {
        stringValue = value;
    } else if ([value respondsToSelector:@selector(stringValue)]) {
        id response = ((id (*)(id, SEL))objc_msgSend)(value, @selector(stringValue));
        if ([response isKindOfClass:[NSString class]]) {
            stringValue = response;
        }
    }

    return [stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSTimeInterval NFBlockedActionDedupeWindow(void) {
    return 2.0;
}

static NSTimeInterval NFBlockedIdentityTTL(void) {
    return 900.0;
}

static NSString *NFBlockedActionRecordKey(NFNotificationRecord *record, NFMatchResult *result) {
    if (!record || !result.shouldBlock) {
        return nil;
    }

    NSString *bulletinID = NFNormalizedStringValue(record.bulletinID);
    NSString *recordID = NFNormalizedStringValue(record.recordID);
    NSString *publisherBulletinID = NFNormalizedStringValue(record.publisherBulletinID);
    if (bulletinID.length == 0 && recordID.length == 0 && publisherBulletinID.length == 0) {
        return nil;
    }

    NSString *matchedPattern = NFNormalizedStringValue(result.matchedPattern);
    NSString *matchedMode = NFNormalizedStringValue(result.matchedMode);

    // For whitelist default block mode with no pattern, include content hash to distinguish different notifications
    if (matchedPattern.length == 0 && [matchedMode isEqualToString:NFMatchModeWhitelistDefault]) {
        NSString *contentForHash = [NSString stringWithFormat:@"%@|%@|%@",
                                    NFNormalizedStringValue(record.title) ?: @"",
                                    NFNormalizedStringValue(record.subtitle) ?: @"",
                                    NFNormalizedStringValue(record.messageText) ?: @""];
        matchedPattern = [NSString stringWithFormat:@"content:%lu", (unsigned long)[contentForHash hash]];
    }

    return [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@|%@",
                                      NFNormalizedStringValue(record.bundleIdentifier) ?: @"",
                                      NFNormalizedStringValue(record.sectionID) ?: @"",
                                      bulletinID ?: @"",
                                      recordID ?: @"",
                                      publisherBulletinID ?: @"",
                                      NFNormalizedStringValue(result.matchedScope) ?: @"",
                                      matchedPattern ?: @""];
}

static NSArray<NSString *> *NFBlockedIdentityKeysForRecord(NFNotificationRecord *record) {
    NSMutableArray<NSString *> *keys = [NSMutableArray array];

    NSString *bulletinID = NFNormalizedStringValue(record.bulletinID);
    if (bulletinID.length > 0) {
        [keys addObject:[NSString stringWithFormat:@"bulletin:%@", bulletinID]];
    }

    NSString *recordID = NFNormalizedStringValue(record.recordID);
    if (recordID.length > 0) {
        [keys addObject:[NSString stringWithFormat:@"record:%@", recordID]];
    }

    NSString *publisherBulletinID = NFNormalizedStringValue(record.publisherBulletinID);
    if (publisherBulletinID.length > 0) {
        [keys addObject:[NSString stringWithFormat:@"publisher:%@", publisherBulletinID]];
    }

    return keys;
}

static void NFPurgeExpiredBlockedIdentityEntriesLocked(NSTimeInterval now) {
    NSTimeInterval ttl = NFBlockedIdentityTTL();
    NSMutableArray<NSString *> *expiredKeys = [NSMutableArray array];

    [NFBlockedIdentityCache enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSDictionary *entry, BOOL *stop) {
        NSNumber *timestamp = [entry[@"timestamp"] respondsToSelector:@selector(doubleValue)] ? entry[@"timestamp"] : nil;
        if (!timestamp || (now - timestamp.doubleValue) > ttl) {
            [expiredKeys addObject:key];
        }
    }];

    if (expiredKeys.count > 0) {
        [NFBlockedIdentityCache removeObjectsForKeys:expiredKeys];
    }
}

static BOOL NFIsExplicitAllowResult(NFMatchResult *result) {
    return !result.shouldBlock && [result.matchedMode isEqualToString:NFMatchModeExclude];
}

static void NFRememberBlockedIdentityForRecord(NFNotificationRecord *record, NFMatchResult *result) {
    if (!record || !result.shouldBlock) {
        return;
    }

    NSArray<NSString *> *identityKeys = NFBlockedIdentityKeysForRecord(record);
    if (identityKeys.count == 0) {
        return;
    }

    NSDictionary *entry = @{
        @"timestamp": @([[NSDate date] timeIntervalSince1970]),
        @"matchedScope": result.matchedScope ?: @"",
        @"matchedMode": result.matchedMode ?: @"",
        @"matchedPattern": result.matchedPattern ?: @""
    };

    dispatch_sync(NFBlockedIdentityQueue, ^{
        NFPurgeExpiredBlockedIdentityEntriesLocked([entry[@"timestamp"] doubleValue]);
        for (NSString *key in identityKeys) {
            NFBlockedIdentityCache[key] = entry;
        }
    });
}

static NSDictionary *NFCachedBlockedIdentityEntryForRecord(NFNotificationRecord *record) {
    NSArray<NSString *> *identityKeys = NFBlockedIdentityKeysForRecord(record);
    if (identityKeys.count == 0) {
        return nil;
    }

    __block NSDictionary *matchedEntry = nil;
    dispatch_sync(NFBlockedIdentityQueue, ^{
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        NFPurgeExpiredBlockedIdentityEntriesLocked(now);
        for (NSString *key in identityKeys) {
            NSDictionary *entry = NFBlockedIdentityCache[key];
            if (entry) {
                matchedEntry = entry;
                break;
            }
        }
    });

    return matchedEntry;
}

static NFMatchResult *NFCachedBlockedIdentityResultForRecord(NFNotificationRecord *record) {
    NSDictionary *entry = NFCachedBlockedIdentityEntryForRecord(record);
    if (!entry) {
        return nil;
    }

    NFMatchResult *result = [[NFMatchResult alloc] init];
    result.shouldBlock = YES;
    result.matchedScope = [entry[@"matchedScope"] isKindOfClass:[NSString class]] ? entry[@"matchedScope"] : nil;
    result.matchedMode = [entry[@"matchedMode"] isKindOfClass:[NSString class]] ? entry[@"matchedMode"] : nil;
    result.matchedPattern = [entry[@"matchedPattern"] isKindOfClass:[NSString class]] ? entry[@"matchedPattern"] : nil;
    return result;
}

static void NFClearTransientBlockedCaches(void) {
    if (NFBlockedActionQueue) {
        dispatch_sync(NFBlockedActionQueue, ^{
            [NFBlockedActionTimestamps removeAllObjects];
        });
    }

    if (NFBlockedIdentityQueue) {
        dispatch_sync(NFBlockedIdentityQueue, ^{
            [NFBlockedIdentityCache removeAllObjects];
        });
    }
}

static NSString *NFNotificationHistoryRecordKeyFromRecord(NFNotificationRecord *record) {
    if (!record) {
        return nil;
    }

    NSString *bundleIdentifier = NFNormalizedStringValue(record.bundleIdentifier);
    NSString *bulletinID = NFNormalizedStringValue(record.bulletinID);
    NSString *recordID = NFNormalizedStringValue(record.recordID);
    NSString *publisherBulletinID = NFNormalizedStringValue(record.publisherBulletinID);
    NSString *title = NFNormalizedStringValue(record.title);
    NSString *message = NFNormalizedStringValue(record.messageText.length > 0 ? record.messageText : record.joinedText);

    if (bulletinID.length > 0) {
        return [NSString stringWithFormat:@"%@|bulletin|%@", bundleIdentifier ?: @"", bulletinID];
    }
    if (recordID.length > 0) {
        return [NSString stringWithFormat:@"%@|record|%@", bundleIdentifier ?: @"", recordID];
    }
    if (publisherBulletinID.length > 0) {
        return [NSString stringWithFormat:@"%@|publisher|%@", bundleIdentifier ?: @"", publisherBulletinID];
    }
    if (bundleIdentifier.length == 0 || (title.length == 0 && message.length == 0)) {
        return nil;
    }
    return [NSString stringWithFormat:@"%@|content|%@|%@", bundleIdentifier, title ?: @"", message ?: @""];
}

// 与 NFReplaceNotificationHistoryMirrorEntriesForBundleIdentifier 一致的字段提取，
// 供不需要重建 NFNotificationRecord 的批量合并路径使用。
static NSString *NFNotificationHistoryRecordKeyFromDictionaryEntry(NSDictionary *entry) {
    if (![entry isKindOfClass:[NSDictionary class]]) {
        return nil;
    }

    NSString *bundleIdentifier = NFNormalizedStringValue(entry[NFLogBundleIdentifierKey]);
    NSString *bulletinID = NFNormalizedStringValue(entry[NFLogBulletinIDKey]);
    NSString *recordID = NFNormalizedStringValue(entry[NFLogRecordIDKey]);
    NSString *publisherBulletinID = NFNormalizedStringValue(entry[NFLogPublisherBulletinIDKey]);
    NSString *title = NFNormalizedStringValue(entry[NFLogTitleKey]);
    NSString *message = NFNormalizedStringValue(entry[NFLogMessageKey]) ?: NFNormalizedStringValue(entry[NFLogBodyKey]);
    NSString *joinedText = NFNormalizedStringValue(entry[NFLogJoinedTextKey]);
    if (message.length == 0) {
        message = joinedText;
    }

    if (bulletinID.length > 0) {
        return [NSString stringWithFormat:@"%@|bulletin|%@", bundleIdentifier ?: @"", bulletinID];
    }
    if (recordID.length > 0) {
        return [NSString stringWithFormat:@"%@|record|%@", bundleIdentifier ?: @"", recordID];
    }
    if (publisherBulletinID.length > 0) {
        return [NSString stringWithFormat:@"%@|publisher|%@", bundleIdentifier ?: @"", publisherBulletinID];
    }
    if (bundleIdentifier.length == 0 || (title.length == 0 && message.length == 0)) {
        return nil;
    }
    return [NSString stringWithFormat:@"%@|content|%@|%@", bundleIdentifier, title ?: @"", message ?: @""];
}

static NSDictionary *NFNotificationHistoryDictionaryFromRecord(NFNotificationRecord *record) {
    if (!record) {
        return nil;
    }

    NSMutableDictionary *entry = [[record dictionaryRepresentation] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (record.timestamp) {
        entry[NFLogTimestampKey] = @([record.timestamp timeIntervalSince1970]);
    }
    return [entry copy];
}

static void NFStoreNotificationHistoryRecord(NFNotificationRecord *record) {
    NSString *recordKey = NFNotificationHistoryRecordKeyFromRecord(record);
    NSDictionary *entry = NFNotificationHistoryDictionaryFromRecord(record);
    if (recordKey.length == 0 || !entry) {
        return;
    }

    dispatch_sync(NFNotificationHistoryQueue, ^{
        NFNotificationHistoryEntriesByKey[recordKey] = entry;
        NFPersistNotificationHistoryMirrorEntriesLocked();
    });
}

static NSArray<NSDictionary *> *NFSortedNotificationHistoryEntriesFromDictionaryEntries(NSArray<NSDictionary *> *entries) {
    return [entries sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *lhs, NSDictionary *rhs) {
        NSTimeInterval lhsTimestamp = [lhs[NFLogTimestampKey] respondsToSelector:@selector(doubleValue)] ? [lhs[NFLogTimestampKey] doubleValue] : 0;
        NSTimeInterval rhsTimestamp = [rhs[NFLogTimestampKey] respondsToSelector:@selector(doubleValue)] ? [rhs[NFLogTimestampKey] doubleValue] : 0;
        if (lhsTimestamp > rhsTimestamp) {
            return NSOrderedAscending;
        }
        if (lhsTimestamp < rhsTimestamp) {
            return NSOrderedDescending;
        }
        return NSOrderedSame;
    }];
}

static void NFPersistNotificationHistoryMirrorEntriesLocked(void) {
    NSArray<NSDictionary *> *entries = NFSortedNotificationHistoryEntriesFromDictionaryEntries([NFNotificationHistoryEntriesByKey allValues]);
    NSString *snapshotPath = NFNotificationHistorySnapshotFilePath();
    NSString *directoryPath = [snapshotPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directoryPath
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [entries writeToFile:snapshotPath atomically:YES];
}

static void NFRememberNotificationHistoryDataProvider(id dataProvider) {
    NSString *sectionIdentifier = NFNormalizedStringValue(NFCallObject(dataProvider, @"sectionIdentifier"));
    if (sectionIdentifier.length == 0) {
        sectionIdentifier = NFNormalizedStringValue(NFCallObject(dataProvider, @"sectionID"));
    }
    if (sectionIdentifier.length == 0) {
        return;
    }

    dispatch_sync(NFNotificationHistoryQueue, ^{
        NFNotificationHistoryDataProviders[sectionIdentifier] = dataProvider;
    });
}

static NSArray<NSDictionary *> *NFNotificationHistoryEntriesFromBulletins(id bulletins, NSString *bundleIdentifier) {
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
    id collection = ([bulletins isKindOfClass:[NSSet class]] || [bulletins isKindOfClass:[NSArray class]]) ? bulletins : nil;
    for (id bulletin in collection) {
        NFNotificationRecord *record = [NFNotificationRecord recordFromBulletin:bulletin];
        if (record.bundleIdentifier.length == 0) {
            record.bundleIdentifier = bundleIdentifier;
        }
        NSDictionary *entry = NFNotificationHistoryDictionaryFromRecord(record);
        if (entry) {
            [entries addObject:entry];
        }
    }
    return NFSortedNotificationHistoryEntriesFromDictionaryEntries(entries);
}

static BOOL NFDataProviderSupportsAsyncBulletinFetch(id dataProvider) {
    return dataProvider != nil &&
           [dataProvider respondsToSelector:NSSelectorFromString(@"bulletinsWithRequestParameters:lastCleared:completion:")];
}

static id NFMakeBulletinRequestParameters(NSUInteger maximumCount, NSString *sectionIdentifier) {
    Class parametersClass = objc_getClass("BBBulletinRequestParameters");
    if (!parametersClass) {
        return nil;
    }
    SEL selector = NSSelectorFromString(@"requestParametersForDestination:withSinceDate:maximumCount:enabledSectionIDs:");
    if (![parametersClass respondsToSelector:selector]) {
        return nil;
    }
    // iOS 18.4：工厂方法断言 IsSingleListTypeDestination(destination)，只接受单个列表目的地 2
    //（通知中心），传 ~0ULL 会抛 NSInternalInconsistencyException；最大条数与旧接口保持一致。
    static const unsigned long long NFBulletinListDestinationNotificationCenter = 2ULL;
    // 与 SpringBoard 自身调用保持一致：必须带上目标 sectionID，否则 dataProvider 返回空集合。
    NSSet *enabledSectionIDs = sectionIdentifier.length > 0 ? [NSSet setWithObject:sectionIdentifier] : nil;
    NSDate *sinceDate = [NSDate dateWithTimeIntervalSinceNow:-7 * 24 * 60 * 60];
    return ((id (*)(id, SEL, unsigned long long, id, long long, id))objc_msgSend)(parametersClass,
                                                                                selector,
                                                                                NFBulletinListDestinationNotificationCenter,
                                                                                sinceDate,
                                                                                (long long)maximumCount,
                                                                                enabledSectionIDs);
}

static void NFFetchBulletinsFromDataProvider(id dataProvider,
                                             NSUInteger count,
                                             NFBulletinCollectionCompletionBlock completion) {
    if (!dataProvider || !completion) {
        return;
    }

    SEL asyncSelector = NSSelectorFromString(@"bulletinsWithRequestParameters:lastCleared:completion:");
    if ([dataProvider respondsToSelector:asyncSelector]) {
        NSString *sectionIdentifier = NFNormalizedStringValue(NFCallObject(dataProvider, @"sectionIdentifier"));
        if (sectionIdentifier.length == 0) {
            sectionIdentifier = NFNormalizedStringValue(NFCallObject(dataProvider, @"sectionID"));
        }
        id parameters = NFMakeBulletinRequestParameters(count, sectionIdentifier);
        NFBulletinCollectionCompletionBlock copiedCompletion = [completion copy];
        NFPerformAsyncOrInlineOnBBServerQueue(^{
            // iOS 18.4 的 completion 只传一个参数（NSSet），声明成两个参数会读取到垃圾寄存器导致崩溃。
            id completionBlock = [^(id first) {
                id bulletins = nil;
                if ([first isKindOfClass:[NSSet class]] || [first isKindOfClass:[NSArray class]]) {
                    bulletins = first;
                }
                copiedCompletion(bulletins);
            } copy];
            ((void (*)(id, SEL, id, id, id))objc_msgSend)(dataProvider, asyncSelector, parameters, nil, completionBlock);
        });
        return;
    }

    SEL legacySelector = NSSelectorFromString(@"bulletinsFilteredBy:count:lastCleared:");
    if ([dataProvider respondsToSelector:legacySelector]) {
        id bulletins = ((id (*)(id, SEL, NSUInteger, NSUInteger, id))objc_msgSend)(dataProvider, legacySelector, 0, count, nil);
        if ([bulletins isKindOfClass:[NSSet class]] || [bulletins isKindOfClass:[NSArray class]]) {
            completion(bulletins);
            return;
        }
    }
    completion(nil);
}

static void NFPrimeNotificationHistoryForDataProvider(id dataProvider) {
    NSString *bundleIdentifier = NFNormalizedStringValue(NFCallObject(dataProvider, @"sectionIdentifier"));
    if (bundleIdentifier.length == 0) {
        bundleIdentifier = NFNormalizedStringValue(NFCallObject(dataProvider, @"sectionID"));
    }
    if (bundleIdentifier.length == 0) {
        return;
    }

    @try {
        if (NFDataProviderSupportsAsyncBulletinFetch(dataProvider)) {
            NFFetchBulletinsFromDataProvider(dataProvider, 200, ^(id bulletins) {
                if (!bulletins) {
                    return;
                }
                NSArray<NSDictionary *> *entries = NFNotificationHistoryEntriesFromBulletins(bulletins, bundleIdentifier);
                // 部分 section（如 Clock 计时器）的 dataProvider 实时拉取恒为空，不能清空镜像里已追踪的条目。
                if (entries.count == 0 && NFNotificationHistoryMirrorEntriesForBundleIdentifier(bundleIdentifier, 1).count > 0) {
                    return;
                }
                NFReplaceNotificationHistoryMirrorEntriesForBundleIdentifier(bundleIdentifier, entries);
            });
            return;
        }

        NSSet *bulletins = nil;
        if ([dataProvider respondsToSelector:@selector(bulletinsFilteredBy:count:lastCleared:)]) {
            bulletins = ((id (*)(id, SEL, NSUInteger, NSUInteger, id))objc_msgSend)(dataProvider,
                                                                                     @selector(bulletinsFilteredBy:count:lastCleared:),
                                                                                     0,
                                                                                     200,
                                                                                     nil);
        }
        if (![bulletins isKindOfClass:[NSSet class]]) {
            return;
        }

        NSArray<NSDictionary *> *sortedEntries = NFNotificationHistoryEntriesFromBulletins(bulletins, bundleIdentifier);
        NFReplaceNotificationHistoryMirrorEntriesForBundleIdentifier(bundleIdentifier, sortedEntries);
    } @catch (NSException *exception) {
        // Silently fail if notification history priming fails - this is non-critical functionality
    }
}

static void NFRememberNotificationHistoryDataProviderForSectionFromServer(id server, NSString *sectionIdentifier) {
    if (!server || sectionIdentifier.length == 0) {
        return;
    }

    @try {
        __block id dataProvider = nil;
        // iOS 18.4 起 dataProviderForSectionID: 带 BBServer 队列断言，必须在该队列上调用。
        NFPerformSyncOrInlineOnBBServerQueue(^{
            SEL selector = NSSelectorFromString(@"dataProviderForSectionID:");
            if (![server respondsToSelector:selector]) {
                return;
            }
            dataProvider = ((id (*)(id, SEL, id))objc_msgSend)(server, selector, sectionIdentifier);
        });
        if (dataProvider) {
            NFRememberNotificationHistoryDataProvider(dataProvider);
            NFPrimeNotificationHistoryForDataProvider(dataProvider);
        }
    } @catch (NSException *exception) {
        // Silently fail if notification history tracking fails - this is non-critical functionality
    }
}

static NSArray<NSDictionary *> *NFNotificationHistoryMirrorEntriesForBundleIdentifier(NSString *bundleIdentifier, NSUInteger limit) {
    __block NSArray<NSDictionary *> *entries = nil;
    dispatch_sync(NFNotificationHistoryQueue, ^{
        NSMutableArray<NSDictionary *> *matches = [NSMutableArray array];
        [NFNotificationHistoryEntriesByKey enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSDictionary *entry, BOOL *stop) {
            NSString *entryBundleIdentifier = [entry[NFLogBundleIdentifierKey] isKindOfClass:[NSString class]] ? entry[NFLogBundleIdentifierKey] : @"";
            if (![entryBundleIdentifier isEqualToString:bundleIdentifier]) {
                return;
            }
            [matches addObject:entry];
        }];
        NSArray<NSDictionary *> *sortedEntries = NFSortedNotificationHistoryEntriesFromDictionaryEntries(matches);
        if (limit > 0 && sortedEntries.count > limit) {
            sortedEntries = [sortedEntries subarrayWithRange:NSMakeRange(0, limit)];
        }
        entries = sortedEntries;
    });
    return entries ?: @[];
}

static void NFReplaceNotificationHistoryMirrorEntriesForBundleIdentifier(NSString *bundleIdentifier,
                                                                         NSArray<NSDictionary *> *entries) {
    if (bundleIdentifier.length == 0) {
        return;
    }

    dispatch_sync(NFNotificationHistoryQueue, ^{
        NSMutableArray<NSString *> *keysToRemove = [NSMutableArray array];
        [NFNotificationHistoryEntriesByKey enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSDictionary *entry, BOOL *stop) {
            NSString *entryBundleIdentifier = [entry[NFLogBundleIdentifierKey] isKindOfClass:[NSString class]] ? entry[NFLogBundleIdentifierKey] : @"";
            if ([entryBundleIdentifier isEqualToString:bundleIdentifier]) {
                [keysToRemove addObject:key];
            }
        }];
        if (keysToRemove.count > 0) {
            [NFNotificationHistoryEntriesByKey removeObjectsForKeys:keysToRemove];
        }

        for (NSDictionary *entry in entries) {
            if (![entry isKindOfClass:[NSDictionary class]]) {
                continue;
            }
            NFNotificationRecord *record = [[NFNotificationRecord alloc] init];
            record.bundleIdentifier = [entry[NFLogBundleIdentifierKey] isKindOfClass:[NSString class]] ? entry[NFLogBundleIdentifierKey] : bundleIdentifier;
            record.sectionID = [entry[NFLogSectionIDKey] isKindOfClass:[NSString class]] ? entry[NFLogSectionIDKey] : nil;
            record.bulletinID = [entry[NFLogBulletinIDKey] isKindOfClass:[NSString class]] ? entry[NFLogBulletinIDKey] : nil;
            record.recordID = [entry[NFLogRecordIDKey] isKindOfClass:[NSString class]] ? entry[NFLogRecordIDKey] : nil;
            record.publisherBulletinID = [entry[NFLogPublisherBulletinIDKey] isKindOfClass:[NSString class]] ? entry[NFLogPublisherBulletinIDKey] : nil;
            record.title = [entry[NFLogTitleKey] isKindOfClass:[NSString class]] ? entry[NFLogTitleKey] : nil;
            record.subtitle = [entry[NFLogSubtitleKey] isKindOfClass:[NSString class]] ? entry[NFLogSubtitleKey] : nil;
            record.header = [entry[NFLogHeaderKey] isKindOfClass:[NSString class]] ? entry[NFLogHeaderKey] : nil;
            record.body = [entry[NFLogBodyKey] isKindOfClass:[NSString class]] ? entry[NFLogBodyKey] : nil;
            record.message = [entry[NFLogMessageKey] isKindOfClass:[NSString class]] ? entry[NFLogMessageKey] : nil;
            record.messageText = NFNormalizedStringValue(entry[NFLogMessageKey]) ?: NFNormalizedStringValue(entry[NFLogBodyKey]) ?: @"";
            record.joinedText = [entry[NFLogJoinedTextKey] isKindOfClass:[NSString class]] ? entry[NFLogJoinedTextKey] : @"";
            NSTimeInterval timestamp = [entry[NFLogTimestampKey] respondsToSelector:@selector(doubleValue)] ? [entry[NFLogTimestampKey] doubleValue] : [[NSDate date] timeIntervalSince1970];
            record.timestamp = [NSDate dateWithTimeIntervalSince1970:timestamp];

            NSString *recordKey = NFNotificationHistoryRecordKeyFromRecord(record);
            if (recordKey.length > 0) {
                NFNotificationHistoryEntriesByKey[recordKey] = entry;
            }
        }
        NFPersistNotificationHistoryMirrorEntriesLocked();
    });
}

static NSArray<NSDictionary *> *NFNotificationHistoryLiveEntriesForBundleIdentifier(NSString *bundleIdentifier, NSUInteger limit) {
    __block NSArray<NSDictionary *> *resultEntries = nil;

    @try {
        __block id dataProvider = nil;
        NFPerformSyncOrInlineOnBBServerQueue(^{
            dispatch_sync(NFNotificationHistoryQueue, ^{
                dataProvider = NFNotificationHistoryDataProviders[bundleIdentifier];
            });
            if (!dataProvider && NFCurrentBBServer) {
                NFRememberNotificationHistoryDataProviderForSectionFromServer(NFCurrentBBServer, bundleIdentifier);
                dispatch_sync(NFNotificationHistoryQueue, ^{
                    dataProvider = NFNotificationHistoryDataProviders[bundleIdentifier];
                });
            }
        });
        if (!dataProvider) {
            return nil;
        }

        NSUInteger count = limit > 0 ? limit : 200;

        if (NFDataProviderSupportsAsyncBulletinFetch(dataProvider)) {
            // 异步接口的 completion 可能回到 BBServer 队列；当前已在 BBServer 队列时不能阻塞等待。
            if (dispatch_get_specific(NFBBServerQueueSpecificKey) == NFBBServerQueueSpecificKey) {
                return nil;
            }

            dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
            __block NSArray<NSDictionary *> *sortedEntries = nil;
            NFFetchBulletinsFromDataProvider(dataProvider, count, ^(id bulletins) {
                if (bulletins) {
                    sortedEntries = NFNotificationHistoryEntriesFromBulletins(bulletins, bundleIdentifier);
                }
                dispatch_semaphore_signal(semaphore);
            });
            if (dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC))) != 0) {
                return nil;
            }
            if (!sortedEntries) {
                return nil;
            }
            // 实时拉取为空但镜像里有已追踪条目时（例如 Clock 计时器通知不通过该接口返回），回退镜像。
            if (sortedEntries.count == 0 && NFNotificationHistoryMirrorEntriesForBundleIdentifier(bundleIdentifier, 1).count > 0) {
                return nil;
            }

            NFReplaceNotificationHistoryMirrorEntriesForBundleIdentifier(bundleIdentifier, sortedEntries);
            if (limit > 0 && sortedEntries.count > limit) {
                sortedEntries = [sortedEntries subarrayWithRange:NSMakeRange(0, limit)];
            }
            resultEntries = sortedEntries;
            return resultEntries;
        }

        NFPerformSyncOrInlineOnBBServerQueue(^{
            NSSet *bulletins = nil;
            if ([dataProvider respondsToSelector:@selector(bulletinsFilteredBy:count:lastCleared:)]) {
                bulletins = ((id (*)(id, SEL, NSUInteger, NSUInteger, id))objc_msgSend)(dataProvider,
                                                                                         @selector(bulletinsFilteredBy:count:lastCleared:),
                                                                                         0,
                                                                                         count,
                                                                                         nil);
            }
            if (![bulletins isKindOfClass:[NSSet class]]) {
                return;
            }

            NSArray<NSDictionary *> *sortedEntries = NFNotificationHistoryEntriesFromBulletins(bulletins, bundleIdentifier);
            NFReplaceNotificationHistoryMirrorEntriesForBundleIdentifier(bundleIdentifier, sortedEntries);
            if (limit > 0 && sortedEntries.count > limit) {
                sortedEntries = [sortedEntries subarrayWithRange:NSMakeRange(0, limit)];
            }
            resultEntries = sortedEntries;
        });
    } @catch (NSException *exception) {
        // Silently fail if notification history retrieval fails - this is non-critical functionality
        resultEntries = nil;
    }

    return resultEntries;
}

static void NFPostNotificationHistoryRefreshStatus(NSString *requestIdentifier,
                                                   NSString *bundleIdentifier,
                                                   NSString *source,
                                                   NSString *errorMessage) {
    if (requestIdentifier.length == 0 || bundleIdentifier.length == 0) {
        return;
    }

    NSMutableDictionary *status = [NSMutableDictionary dictionary];
    status[NFNotificationHistoryRequestIdentifierKey] = requestIdentifier;
    status[NFNotificationHistoryBundleIdentifierKey] = bundleIdentifier;
    status[NFNotificationHistorySourceKey] = source.length > 0 ? source : NFNotificationHistorySourceMirror;
    status[NFNotificationHistoryUpdatedAtKey] = @([[NSDate date] timeIntervalSince1970]);
    if (errorMessage.length > 0) {
        status[NFNotificationHistoryErrorKey] = errorMessage;
    }

    NSString *statusPath = NFNotificationHistoryRefreshStatusFilePath();
    NSString *directoryPath = [statusPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:directoryPath
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [status writeToFile:statusPath atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (CFStringRef)NFNotificationHistoryRefreshCompletedNotification,
                                         NULL,
                                         NULL,
                                         YES);
}

// 全局扫描：遍历已注册的全部 dataProvider，逐个 section 取实时条目，
// 合并后整体写回快照镜像。任一 section 失败时跳过该 section，其余继续。
static void NFProcessNotificationHistoryRefreshRequestForAllApps(NSString *requestIdentifier, NSUInteger limit) {
    __block NSArray<NSString *> *bundleIdentifiers = nil;
    dispatch_sync(NFNotificationHistoryQueue, ^{
        bundleIdentifiers = [NFNotificationHistoryDataProviders allKeys];
    });

    NSMutableArray<NSDictionary *> *allEntries = [NSMutableArray array];
    NSMutableArray<NSString *> *liveBundleIdentifiers = [NSMutableArray array];
    __block BOOL anyLive = NO;

    for (NSString *sectionIdentifier in bundleIdentifiers) {
        @try {
            NSArray<NSDictionary *> *sectionEntries = NFNotificationHistoryLiveEntriesForBundleIdentifier(sectionIdentifier, limit);
            if (sectionEntries) {
                anyLive = YES;
                [liveBundleIdentifiers addObject:sectionIdentifier];
                [allEntries addObjectsFromArray:sectionEntries];
            }
        } @catch (NSException *exception) {
            // 单个 section 失败不影响其余应用的历史刷新。
        }
    }

    NSString *source = anyLive ? NFNotificationHistorySourceLive : NFNotificationHistorySourceMirror;
    if (anyLive) {
        dispatch_sync(NFNotificationHistoryQueue, ^{
            NSMutableArray<NSString *> *keysToRemove = [NSMutableArray array];
            [NFNotificationHistoryEntriesByKey enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSDictionary *entry, BOOL *stop) {
                NSString *entryBundleIdentifier = [entry[NFLogBundleIdentifierKey] isKindOfClass:[NSString class]] ? entry[NFLogBundleIdentifierKey] : @"";
                // 仅替换本次实时取到数据的 section；回退镜像的 section（如 Clock）保留已追踪条目。
                if ([liveBundleIdentifiers containsObject:entryBundleIdentifier]) {
                    [keysToRemove addObject:key];
                }
            }];
            if (keysToRemove.count > 0) {
                [NFNotificationHistoryEntriesByKey removeObjectsForKeys:keysToRemove];
            }

            for (NSDictionary *entry in allEntries) {
                if (![entry isKindOfClass:[NSDictionary class]]) {
                    continue;
                }
                NSString *recordKey = NFNotificationHistoryRecordKeyFromDictionaryEntry(entry);
                if (recordKey.length > 0) {
                    NFNotificationHistoryEntriesByKey[recordKey] = entry;
                }
            }
            NFPersistNotificationHistoryMirrorEntriesLocked();
        });
    }

    NFPostNotificationHistoryRefreshStatus(requestIdentifier, NFNotificationHistoryAllAppsIdentifier, source, nil);
}

static void NFProcessNotificationHistoryRefreshRequest(void) {
    NSDictionary *request = [NSDictionary dictionaryWithContentsOfFile:NFNotificationHistoryRefreshRequestFilePath()];
    if (![request isKindOfClass:[NSDictionary class]]) {
        return;
    }

    NSString *requestIdentifier = NFNormalizedStringValue(request[NFNotificationHistoryRequestIdentifierKey]);
    NSString *bundleIdentifier = NFNormalizedStringValue(request[NFNotificationHistoryBundleIdentifierKey]);
    NSUInteger limit = [request[NFNotificationHistoryLimitKey] respondsToSelector:@selector(unsignedIntegerValue)] ?
        [request[NFNotificationHistoryLimitKey] unsignedIntegerValue] :
        200;
    if (requestIdentifier.length == 0 || bundleIdentifier.length == 0) {
        return;
    }

    if ([bundleIdentifier isEqualToString:NFNotificationHistoryAllAppsIdentifier]) {
        NFProcessNotificationHistoryRefreshRequestForAllApps(requestIdentifier, limit);
        return;
    }

    NSArray<NSDictionary *> *liveEntries = NFNotificationHistoryLiveEntriesForBundleIdentifier(bundleIdentifier, limit);
    NSString *source = liveEntries ? NFNotificationHistorySourceLive : NFNotificationHistorySourceMirror;
    if (!liveEntries) {
        (void)NFNotificationHistoryMirrorEntriesForBundleIdentifier(bundleIdentifier, limit);
    }

    NFPostNotificationHistoryRefreshStatus(requestIdentifier, bundleIdentifier, source, nil);
}

static void NFNotificationHistoryRefreshRequestCallback(CFNotificationCenterRef center,
                                                        void *observer,
                                                        CFStringRef name,
                                                        const void *object,
                                                        CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NFProcessNotificationHistoryRefreshRequest();
        }
    });
}

static NFMatchResult *NFEvaluateRecord(NFNotificationRecord *record) {
    NSDictionary *preferences = NFCopyPreferencesSnapshot();
    NFMatchResult *result = [NFRuleEngine evaluateRecord:record preferences:preferences];
    if (![preferences[NFEnabledKey] boolValue]) {
        return result;
    }

    if (result.shouldBlock) {
        NFRememberBlockedIdentityForRecord(record, result);
        return result;
    }

    if (NFIsExplicitAllowResult(result)) {
        return result;
    }

    NFMatchResult *cachedBlockedResult = NFCachedBlockedIdentityResultForRecord(record);
    if (cachedBlockedResult.shouldBlock) {
        return cachedBlockedResult;
    }

    return result;
}

static BOOL NFShouldPerformBlockedAction(NSString *actionName,
                                         NFNotificationRecord *record,
                                         NFMatchResult *result) {
    NSString *recordKey = NFBlockedActionRecordKey(record, result);
    if (recordKey.length == 0 || actionName.length == 0) {
        return YES;
    }

    NSString *actionKey = [NSString stringWithFormat:@"%@|%@", actionName, recordKey];
    __block BOOL shouldPerform = YES;
    dispatch_sync(NFBlockedActionQueue, ^{
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        NSTimeInterval dedupeWindow = NFBlockedActionDedupeWindow();
        NSMutableArray<NSString *> *expiredKeys = [NSMutableArray array];

        [NFBlockedActionTimestamps enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSNumber *timestamp, BOOL *stop) {
            if (now - timestamp.doubleValue <= dedupeWindow) {
                return;
            }

            [expiredKeys addObject:key];
        }];
        if (expiredKeys.count > 0) {
            [NFBlockedActionTimestamps removeObjectsForKeys:expiredKeys];
        }

        NSNumber *lastTimestamp = NFBlockedActionTimestamps[actionKey];
        if (lastTimestamp && (now - lastTimestamp.doubleValue) <= dedupeWindow) {
            shouldPerform = NO;
            return;
        }

        NFBlockedActionTimestamps[actionKey] = @(now);
    });

    return shouldPerform;
}

static id NFSectionIdentifierCandidate(id obj) {
    id sectionIdentifier = NFCallObject(obj, @"sectionIdentifier");
    if (sectionIdentifier) {
        return sectionIdentifier;
    }

    sectionIdentifier = NFCallObject(obj, @"sectionID");
    if (sectionIdentifier) {
        return sectionIdentifier;
    }

    return NFCallObject(obj, @"section");
}

static void NFBackfillRecordSectionIdentifier(NFNotificationRecord *record, id sectionIdentifier) {
    NSString *resolvedSectionIdentifier = NFNormalizedStringValue(sectionIdentifier);
    if (resolvedSectionIdentifier.length == 0) {
        return;
    }

    if (record.bundleIdentifier.length == 0) {
        record.bundleIdentifier = resolvedSectionIdentifier;
    }
    if (record.sectionID.length == 0) {
        record.sectionID = resolvedSectionIdentifier;
    }
}

static BOOL NFCanDeleteFilteredNotificationWithServer(id server) {
    if (!server) {
        return NO;
    }

    return [server respondsToSelector:NSSelectorFromString(@"dataProviderForSectionID:")] ||
           [server respondsToSelector:NSSelectorFromString(@"_clearBulletinIDs:forSectionID:shouldSync:")];
}

static NSUInteger NFNotificationRecordSignalScore(NFNotificationRecord *record) {
    if (!record) {
        return 0;
    }

    NSUInteger score = 0;
    if (record.bundleIdentifier.length > 0) {
        score += 1;
    }
    if (record.sectionID.length > 0) {
        score += 1;
    }
    if (record.bulletinID.length > 0) {
        score += 1;
    }
    if (record.recordID.length > 0) {
        score += 1;
    }
    if (record.publisherBulletinID.length > 0) {
        score += 1;
    }
    if (record.title.length > 0) {
        score += 2;
    }
    if (record.subtitle.length > 0) {
        score += 1;
    }
    if (record.header.length > 0) {
        score += 1;
    }
    if (record.body.length > 0) {
        score += 2;
    }
    if (record.message.length > 0) {
        score += 2;
    }
    if (record.joinedText.length > 0) {
        score += 3;
    }

    return score;
}

static NFNotificationRecord *NFBestRecordFromNotificationObject(id notificationObject,
                                                                id fallbackSectionIdentifier) {
    NFNotificationRecord *requestRecord = [NFNotificationRecord recordFromNotificationRequest:notificationObject];
    NFBackfillRecordSectionIdentifier(requestRecord, fallbackSectionIdentifier);

    NFNotificationRecord *bulletinRecord = [NFNotificationRecord recordFromBulletin:notificationObject];
    NFBackfillRecordSectionIdentifier(bulletinRecord, fallbackSectionIdentifier);

    if (NFNotificationRecordSignalScore(bulletinRecord) > NFNotificationRecordSignalScore(requestRecord)) {
        return bulletinRecord;
    }

    return requestRecord;
}

static id NFExtractNotificationObjectFromUpdate(id updateOrTransaction) {
    if (!updateOrTransaction) {
        return nil;
    }

    NSArray<NSString *> *selectorNames = @[
        @"bulletin",
        @"bulletinUpdate",
        @"bulletinRequest",
        @"request",
        @"notificationRequest",
        @"update",
        @"modifiedBulletin",
        @"newBulletin"
    ];
    NSMutableArray *pendingObjects = [NSMutableArray arrayWithObject:updateOrTransaction];
    NSMutableSet<NSString *> *visitedObjects = [NSMutableSet set];
    id bestObject = nil;
    NSUInteger bestScore = 0;

    while (pendingObjects.count > 0) {
        id candidate = pendingObjects.firstObject;
        [pendingObjects removeObjectAtIndex:0];

        NSString *candidateKey = [NSString stringWithFormat:@"%p", candidate];
        if ([visitedObjects containsObject:candidateKey]) {
            continue;
        }
        [visitedObjects addObject:candidateKey];

        NSUInteger candidateScore = NFNotificationRecordSignalScore(NFBestRecordFromNotificationObject(candidate, nil));
        if (candidateScore > bestScore) {
            bestScore = candidateScore;
            bestObject = candidate;
        }

        for (NSString *selectorName in selectorNames) {
            id nestedObject = NFCallObject(candidate, selectorName);
            if (nestedObject) {
                [pendingObjects addObject:nestedObject];
            }
        }
    }

    return bestObject ?: updateOrTransaction;
}

static void NFHandleBlockedNotificationObject(id server,
                                              id notificationObject,
                                              NFNotificationRecord *record,
                                              NFMatchResult *result) {
    if (!result.shouldBlock) {
        return;
    }

    if (NFShouldDeleteFilteredNotifications() && NFCanDeleteFilteredNotificationWithServer(server)) {
        if (!NFShouldPerformBlockedAction(@"delete", record, result)) {
            return;
        }
        NFAttemptDeleteFilteredBulletin(server, notificationObject, record, result);
        return;
    }

    if (!NFShouldPerformBlockedAction(@"log", record, result)) {
        return;
    }
    NFAppendBlockedLog(record, result);
}

static void NFTrackNotificationHistoryObject(id server,
                                             id notificationObject,
                                             id fallbackSectionIdentifier) {
    if (!notificationObject) {
        return;
    }

    @try {
        NFNotificationRecord *record = NFBestRecordFromNotificationObject(notificationObject, fallbackSectionIdentifier);
        if (record.bundleIdentifier.length == 0) {
            return;
        }

        if (server) {
            NFCurrentBBServer = server;
            NFRememberNotificationHistoryDataProviderForSectionFromServer(server, record.bundleIdentifier);
        }
        NFStoreNotificationHistoryRecord(record);
    } @catch (NSException *exception) {
        // Silently fail if notification history tracking fails - this is non-critical functionality
    }
}

static BOOL NFShouldBlockNotificationObject(id server,
                                            id notificationObject,
                                            id fallbackSectionIdentifier) {
    if (!notificationObject) {
        return NO;
    }

    NFTrackNotificationHistoryObject(server, notificationObject, fallbackSectionIdentifier);
    NFNotificationRecord *record = NFBestRecordFromNotificationObject(notificationObject,
                                                                      fallbackSectionIdentifier);
    NFMatchResult *result = NFEvaluateRecord(record);
    if (!result.shouldBlock) {
        return NO;
    }

    NFHandleBlockedNotificationObject(server, notificationObject, record, result);
    return YES;
}

static BOOL NFShouldBlockUpdateLikeObject(id server,
                                          id updateOrTransaction,
                                          id fallbackSectionIdentifier) {
    id notificationObject = NFExtractNotificationObjectFromUpdate(updateOrTransaction);
    id resolvedSectionIdentifier = fallbackSectionIdentifier ?: NFSectionIdentifierCandidate(updateOrTransaction);
    return NFShouldBlockNotificationObject(server, notificationObject, resolvedSectionIdentifier);
}

static void NFInvokeBooleanCompletion(id completion) {
    if (!completion) {
        return;
    }

    ((NFBooleanCompletionBlock)completion)(NO);
}

static void NFInvokeBooleanErrorCompletion(id completion) {
    if (!completion) {
        return;
    }

    ((NFBooleanErrorCompletionBlock)completion)(NO, nil);
}

static id NFFilterBulletinRequests(id server,
                                   id sectionIdentifier,
                                   id bulletinRequests,
                                   BOOL *didFilterAnyRequests) {
    NSArray *requestArray = nil;
    BOOL returnsSet = NO;

    if ([bulletinRequests isKindOfClass:[NSArray class]]) {
        requestArray = bulletinRequests;
    } else if ([bulletinRequests isKindOfClass:[NSSet class]]) {
        requestArray = [(NSSet *)bulletinRequests allObjects];
        returnsSet = YES;
    } else {
        if (didFilterAnyRequests) {
            *didFilterAnyRequests = NO;
        }
        return bulletinRequests;
    }

    NSMutableArray *allowedRequests = [NSMutableArray arrayWithCapacity:requestArray.count];
    BOOL didFilter = NO;

    for (id request in requestArray) {
        NFNotificationRecord *record = [NFNotificationRecord recordFromNotificationRequest:request];
        NFBackfillRecordSectionIdentifier(record, sectionIdentifier);

        NFMatchResult *result = NFEvaluateRecord(record);
        if (!result.shouldBlock) {
            [allowedRequests addObject:request];
            continue;
        }

        didFilter = YES;
        NFHandleBlockedNotificationObject(server, request, record, result);
    }

    if (didFilterAnyRequests) {
        *didFilterAnyRequests = didFilter;
    }
    if (!didFilter) {
        return bulletinRequests;
    }

    if (returnsSet) {
        return [NSSet setWithArray:allowedRequests];
    }

    return [allowedRequests copy];
}

static dispatch_queue_t NFBBServerQueue(void) {
    static dispatch_queue_t cachedQueue = NULL;
    if (cachedQueue) {
        return cachedQueue;
    }

    __unsafe_unretained dispatch_queue_t *queuePointer = (__unsafe_unretained dispatch_queue_t *)dlsym(RTLD_DEFAULT, "__BBServerQueue");
    if (!queuePointer) {
        return NULL;
    }
    dispatch_queue_t queue = *queuePointer;
    if (!queue) {
        // __BBServerQueue 在 BBServer 初始化前可能仍为 NULL，不能永久缓存空值。
        return NULL;
    }
    dispatch_queue_set_specific(queue,
                                NFBBServerQueueSpecificKey,
                                NFBBServerQueueSpecificKey,
                                NULL);
    cachedQueue = queue;
    return cachedQueue;
}

static void NFPerformSyncOrInlineOnBBServerQueue(dispatch_block_t block) {
    dispatch_queue_t queue = NFBBServerQueue();
    if (!queue) {
        block();
        return;
    }

    if (dispatch_get_specific(NFBBServerQueueSpecificKey) == NFBBServerQueueSpecificKey) {
        block();
        return;
    }

    dispatch_sync(queue, block);
}

static void NFPerformAsyncOrInlineOnBBServerQueue(dispatch_block_t block) {
    dispatch_queue_t queue = NFBBServerQueue();
    if (!queue) {
        block();
        return;
    }

    if (dispatch_get_specific(NFBBServerQueueSpecificKey) == NFBBServerQueueSpecificKey) {
        block();
        return;
    }

    dispatch_async(queue, block);
}

static void NFAttemptDeleteFilteredBulletin(id server,
                                            id bulletin,
                                            NFNotificationRecord *record,
                                            NFMatchResult *result) {
    NSMutableDictionary *baseLogEntry = NFBuildBlockedLogEntry(record, result);
    if (!baseLogEntry) {
        return;
    }

    baseLogEntry[NFLogDeleteRequestedKey] = @YES;

    NSString *sectionID = record.sectionID.length > 0 ? record.sectionID : NFCallObject(bulletin, @"sectionID");
    if (sectionID.length == 0) {
        sectionID = NFCallObject(bulletin, @"section");
    }
    NSString *bulletinID = record.bulletinID.length > 0 ? record.bulletinID : NFCallObject(bulletin, @"bulletinID");
    NSString *recordID = record.recordID.length > 0 ? record.recordID : NFCallObject(bulletin, @"recordID");
    NSString *publisherBulletinID = record.publisherBulletinID.length > 0 ? record.publisherBulletinID : NFCallObject(bulletin, @"publisherBulletinID");

    if (sectionID.length > 0) {
        baseLogEntry[NFLogSectionIDKey] = sectionID;
    }
    if (bulletinID.length > 0) {
        baseLogEntry[NFLogBulletinIDKey] = bulletinID;
    }
    if (recordID.length > 0) {
        baseLogEntry[NFLogRecordIDKey] = recordID;
    }
    if (publisherBulletinID.length > 0) {
        baseLogEntry[NFLogPublisherBulletinIDKey] = publisherBulletinID;
    }

    if (!server) {
        baseLogEntry[NFLogDeleteStatusKey] = @"skipped";
        baseLogEntry[NFLogDeleteMethodKey] = @"invalid-input";
        if (!NFShouldLogBlockedRecord(record)) {
            return;
        }
        [NFLogStore appendBlockedEntry:baseLogEntry];
        return;
    }

    NFPerformSyncOrInlineOnBBServerQueue(^{
        BOOL clearedExistingEntries = NO;
        NSMutableArray<NSString *> *methods = [NSMutableArray array];

        SEL clearSelector = NSSelectorFromString(@"_clearBulletinIDs:forSectionID:shouldSync:");
        if (sectionID.length > 0 &&
            bulletinID.length > 0 &&
            [server respondsToSelector:clearSelector]) {
            ((void (*)(id, SEL, id, id, BOOL))objc_msgSend)(server,
                                                            clearSelector,
                                                            @[bulletinID],
                                                            sectionID,
                                                            YES);
            clearedExistingEntries = YES;
            [methods addObject:@"clearBulletinIDs"];
        }

        id dataProvider = nil;
        SEL dataProviderSelector = NSSelectorFromString(@"dataProviderForSectionID:");
        if (sectionID.length > 0 && [server respondsToSelector:dataProviderSelector]) {
            dataProvider = ((id (*)(id, SEL, id))objc_msgSend)(server, dataProviderSelector, sectionID);
        }

        if (dataProvider) {
            static NFWithdrawByPublisherBulletinIDFunction withdrawByPublisherBulletinID = NULL;
            static NFWithdrawByRecordIDFunction withdrawByRecordID = NULL;
            static dispatch_once_t onceToken;
            dispatch_once(&onceToken, ^{
                withdrawByPublisherBulletinID = (NFWithdrawByPublisherBulletinIDFunction)dlsym(RTLD_DEFAULT, "BBDataProviderWithdrawBulletinWithPublisherBulletinID");
                withdrawByRecordID = (NFWithdrawByRecordIDFunction)dlsym(RTLD_DEFAULT, "BBDataProviderWithdrawBulletinsWithRecordID");
            });

            if (publisherBulletinID.length > 0 && withdrawByPublisherBulletinID) {
                withdrawByPublisherBulletinID(dataProvider, publisherBulletinID);
                clearedExistingEntries = YES;
                [methods addObject:@"withdrawPublisher"];
            }
            if (recordID.length > 0 && withdrawByRecordID) {
                withdrawByRecordID(dataProvider, recordID);
                clearedExistingEntries = YES;
                [methods addObject:@"withdrawRecord"];
            }
        }

        NSMutableDictionary *completedLogEntry = [baseLogEntry mutableCopy];
        completedLogEntry[NFLogDeleteStatusKey] = clearedExistingEntries ? @"success" : @"failed";
        completedLogEntry[NFLogDeleteMethodKey] = methods.count > 0 ? [methods componentsJoinedByString:@","] : @"none";
        if (!NFShouldLogBlockedRecord(record)) {
            return;
        }
        [NFLogStore appendBlockedEntry:completedLogEntry];
    });
}

%group NFDispatcherHooks

%hook NCNotificationDispatcher

- (void)postNotificationWithRequest:(id)request {
    NFNotificationRecord *record = [NFNotificationRecord recordFromNotificationRequest:request];
    NFMatchResult *result = NFEvaluateRecord(record);
    if (!result.shouldBlock) {
        %orig;
        return;
    }

    if (NFShouldDeleteFilteredNotifications()) {
        // Deletion mode lets the request reach BBServer so we can block at the
        // bulletin layer while still clearing prior Notification Center entries by ID.
        %orig;
        return;
    }

    NFAppendBlockedLog(record, result);
}

%end

%end

%group NFBulletinHooks

%hook BBServer

- (void)publishBulletinRequest:(id)request destinations:(unsigned long long)destinations {
    NFNotificationRecord *record = [NFNotificationRecord recordFromNotificationRequest:request];
    NFMatchResult *result = NFEvaluateRecord(record);
    if (!result.shouldBlock) {
        %orig;
        return;
    }

    NFHandleBlockedNotificationObject(self, request, record, result);
}

- (void)_publishBulletinRequest:(id)request forSectionID:(id)sectionIdentifier forDestinations:(unsigned long long)destinations {
    if (!NFShouldBlockNotificationObject(self, request, sectionIdentifier)) {
        %orig;
    }
}

- (void)updateSection:(id)sectionIdentifier inFeed:(unsigned long long)feed withBulletinRequests:(id)bulletinRequests {
    BOOL didFilterRequests = NO;
    id allowedRequests = NFFilterBulletinRequests(self,
                                                  sectionIdentifier,
                                                  bulletinRequests,
                                                  &didFilterRequests);
    if (!didFilterRequests) {
        %orig;
        return;
    }

    if ([allowedRequests respondsToSelector:@selector(count)] &&
        ((NSUInteger)[allowedRequests count]) > 0) {
        %orig(sectionIdentifier, feed, allowedRequests);
    }
}

- (void)publishBulletin:(id)bulletin destinations:(unsigned long long)destinations {
    NFNotificationRecord *record = [NFNotificationRecord recordFromBulletin:bulletin];
    NFMatchResult *result = NFEvaluateRecord(record);
    if (!result.shouldBlock) {
        %orig;
        return;
    }

    NFHandleBlockedNotificationObject(self, bulletin, record, result);
}

- (void)_modifyBulletin:(id)bulletin {
    if (!NFShouldBlockNotificationObject(self, bulletin, nil)) {
        %orig;
    }
}

- (void)_addBulletin:(id)bulletin {
    if (!NFShouldBlockNotificationObject(self, bulletin, nil)) {
        %orig;
    }
}

- (void)_sendAddBulletin:(id)bulletin toFeeds:(unsigned long long)feeds {
    if (!NFShouldBlockNotificationObject(self, bulletin, nil)) {
        %orig;
    }
}

- (void)_sendModifyBulletin:(id)bulletin toFeeds:(unsigned long long)feeds {
    if (!NFShouldBlockNotificationObject(self, bulletin, nil)) {
        %orig;
    }
}

- (void)_sendBulletinUpdate:(id)update {
    if (!NFShouldBlockUpdateLikeObject(self, update, nil)) {
        %orig;
    }
}

%end

%end

%group NFDataProviderRegistrationHooks

%hook BBServer

- (void)dpManager:(id)manager addDataProvider:(id)dataProvider withSectionInfo:(id)sectionInfo {
    @try {
        if (dataProvider) {
            NFRememberNotificationHistoryDataProvider(dataProvider);
            NFPrimeNotificationHistoryForDataProvider(dataProvider);
        }
    } @catch (NSException *exception) {
        // Silently fail if notification history tracking fails - this is non-critical functionality
    }
    %orig;
}

%end

%end

%group NFLegacyDataProviderRegistrationHooks

%hook BBServer

- (void)_addDataProvider:(id)dataProvider sortSectionsNow:(BOOL)sortSections {
    @try {
        if (dataProvider) {
            NFRememberNotificationHistoryDataProvider(dataProvider);
            NFPrimeNotificationHistoryForDataProvider(dataProvider);
        }
    } @catch (NSException *exception) {
        // Silently fail if notification history tracking fails - this is non-critical functionality
    }
    %orig;
}

%end

%end

%group NFLegacyPublishHooks

%hook BBServer

- (void)publishBulletin:(id)bulletin destinations:(unsigned long long)destinations alwaysToLockScreen:(BOOL)alwaysToLockScreen {
    NFNotificationRecord *record = [NFNotificationRecord recordFromBulletin:bulletin];
    NFMatchResult *result = NFEvaluateRecord(record);
    if (!result.shouldBlock) {
        %orig;
        return;
    }

    NFHandleBlockedNotificationObject(self, bulletin, record, result);
}

%end

%end

%group NFObserverHooks

%hook BBObserver

- (void)updateBulletin:(id)updateTransaction withReply:(id)reply {
    if (NFShouldBlockUpdateLikeObject(nil, updateTransaction, nil)) {
        NFInvokeBooleanCompletion(reply);
        return;
    }

    %orig;
}

- (void)_queue_updateAddBulletin:(id)update withReply:(id)reply {
    if (NFShouldBlockUpdateLikeObject(nil, update, nil)) {
        NFInvokeBooleanCompletion(reply);
        return;
    }

    %orig;
}

- (void)_queue_updateModifyBulletin:(id)update withReply:(id)reply {
    if (NFShouldBlockUpdateLikeObject(nil, update, nil)) {
        NFInvokeBooleanCompletion(reply);
        return;
    }

    %orig;
}

%end

%end

%group NFObserverServerProxyHooks

%hook BBObserverServerProxy

- (void)updateBulletin:(id)updateTransaction withHandler:(id)handler {
    if (NFShouldBlockUpdateLikeObject(nil, updateTransaction, nil)) {
        NFInvokeBooleanCompletion(handler);
        return;
    }

    %orig;
}

%end

%end

%group NFObserverClientProxyHooks

%hook BBObserverClientProxy

- (void)updateBulletin:(id)updateTransaction withHandler:(id)handler {
    if (NFShouldBlockUpdateLikeObject(nil, updateTransaction, nil)) {
        NFInvokeBooleanErrorCompletion(handler);
        return;
    }

    %orig;
}

%end

%end

%group NFDataProviderProxyHooks

%hook BBDataProviderProxy

- (void)addBulletin:(id)bulletin forDestinations:(unsigned long long)destinations {
    if (!NFShouldBlockNotificationObject(nil, bulletin, nil)) {
        %orig;
    }
}

- (void)modifyBulletin:(id)bulletin {
    if (!NFShouldBlockNotificationObject(nil, bulletin, nil)) {
        %orig;
    }
}

%end

%end

%group NFRemoteDataProviderHooks

%hook BBRemoteDataProvider

- (void)addBulletin:(id)bulletin forDestinations:(unsigned long long)destinations {
    if (!NFShouldBlockNotificationObject(nil, bulletin, nil)) {
        %orig;
    }
}

- (void)modifyBulletin:(id)bulletin {
    if (!NFShouldBlockNotificationObject(nil, bulletin, nil)) {
        %orig;
    }
}

%end

%end

%ctor {
    @autoreleasepool {
        NFPreferencesQueue = dispatch_queue_create("com.tune.notificationfilter.preferences", DISPATCH_QUEUE_SERIAL);
        NFBlockedActionQueue = dispatch_queue_create("com.tune.notificationfilter.blocked-actions", DISPATCH_QUEUE_SERIAL);
        NFBlockedActionTimestamps = [NSMutableDictionary dictionary];
        NFBlockedIdentityQueue = dispatch_queue_create("com.tune.notificationfilter.blocked-identities", DISPATCH_QUEUE_SERIAL);
        NFBlockedIdentityCache = [NSMutableDictionary dictionary];
        NFNotificationHistoryQueue = dispatch_queue_create("com.tune.notificationfilter.history", DISPATCH_QUEUE_SERIAL);
        NFNotificationHistoryEntriesByKey = [NSMutableDictionary dictionary];
        NFNotificationHistoryDataProviders = [NSMutableDictionary dictionary];
        NFReloadPreferences();

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        NFPreferencesChangedCallback,
                                        (CFStringRef)NFPreferencesChangedDarwinNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        NFNotificationHistoryRefreshRequestCallback,
                                        (CFStringRef)NFNotificationHistoryRefreshRequestNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        if (objc_getClass("NCNotificationDispatcher")) {
            %init(NFDispatcherHooks);
        }

        Class bbServerClass = objc_getClass("BBServer");
        if (bbServerClass) {
            %init(NFBulletinHooks);
            // iOS 18.4 新增的数据提供者注册回调；旧版仍走 _addDataProvider:sortSectionsNow:。
            if (class_getInstanceMethod(bbServerClass, NSSelectorFromString(@"dpManager:addDataProvider:withSectionInfo:"))) {
                %init(NFDataProviderRegistrationHooks);
            }
            if (class_getInstanceMethod(bbServerClass, NSSelectorFromString(@"_addDataProvider:sortSectionsNow:"))) {
                %init(NFLegacyDataProviderRegistrationHooks);
            }
            if (class_getInstanceMethod(bbServerClass, NSSelectorFromString(@"publishBulletin:destinations:alwaysToLockScreen:"))) {
                %init(NFLegacyPublishHooks);
            }
        }
        if (objc_getClass("BBObserver")) {
            %init(NFObserverHooks);
        }
        if (objc_getClass("BBObserverServerProxy")) {
            %init(NFObserverServerProxyHooks);
        }
        if (objc_getClass("BBObserverClientProxy")) {
            %init(NFObserverClientProxyHooks);
        }
        if (objc_getClass("BBDataProviderProxy")) {
            %init(NFDataProviderProxyHooks);
        }
        if (objc_getClass("BBRemoteDataProvider")) {
            %init(NFRemoteDataProviderHooks);
        }
    }
}
