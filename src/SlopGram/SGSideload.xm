// Fixes for things that break when Instagram is re-signed with someone else's developer account.
// Nothing here is about doomscrolling.
//
// - Login: Instagram keeps its session in keychain groups owned by Meta's team ("MH9GU9K5PX.*").
//   A re-signed app can't touch those, so every save fails and you're logged out on restart.
//   We drop the group from every keychain call, so items land in the app's own group.
// - App groups: same story for the shared "group.com.burbn.instagram" folder; we hand out a
//   private folder instead.
// - TestFlight nag: a re-signed app has a sandbox receipt, which Instagram reads as "TestFlight
//   build" and keeps asking you to update. We report a normal App Store receipt name and refuse
//   to show anything TestFlight-flavoured.
%config(generator=internal)

#import <UIKit/UIKit.h>
#import <Security/Security.h>
#import <dlfcn.h>
#import "SGRebind.h"

// MARK: Keychain

static OSStatus (*SGOrigItemAdd)(CFDictionaryRef, CFTypeRef *);
static OSStatus (*SGOrigItemCopyMatching)(CFDictionaryRef, CFTypeRef *);
static OSStatus (*SGOrigItemUpdate)(CFDictionaryRef, CFDictionaryRef);
static OSStatus (*SGOrigItemDelete)(CFDictionaryRef);

static int SGKeychainRewrites = 0;

// Returns a +1 copy without the access group, or NULL if there was nothing to remove
static CFDictionaryRef SGWithoutGroup(CFDictionaryRef dict) {
    if (!dict || !CFDictionaryContainsKey(dict, kSecAttrAccessGroup)) return NULL;
    CFMutableDictionaryRef copy = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, dict);
    CFDictionaryRemoveValue(copy, kSecAttrAccessGroup);
    __atomic_add_fetch(&SGKeychainRewrites, 1, __ATOMIC_RELAXED);
    return copy;
}

static OSStatus SGItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    CFDictionaryRef fixed = SGWithoutGroup(attributes);
    OSStatus status = SGOrigItemAdd(fixed ?: attributes, result);
    if (fixed) CFRelease(fixed);
    return status;
}

static OSStatus SGItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    CFDictionaryRef fixed = SGWithoutGroup(query);
    OSStatus status = SGOrigItemCopyMatching(fixed ?: query, result);
    if (fixed) CFRelease(fixed);
    return status;
}

static OSStatus SGItemUpdate(CFDictionaryRef query, CFDictionaryRef attributes) {
    CFDictionaryRef fixedQuery = SGWithoutGroup(query);
    CFDictionaryRef fixedAttributes = SGWithoutGroup(attributes);
    OSStatus status = SGOrigItemUpdate(fixedQuery ?: query, fixedAttributes ?: attributes);
    if (fixedQuery) CFRelease(fixedQuery);
    if (fixedAttributes) CFRelease(fixedAttributes);
    return status;
}

static OSStatus SGItemDelete(CFDictionaryRef query) {
    CFDictionaryRef fixed = SGWithoutGroup(query);
    OSStatus status = SGOrigItemDelete(fixed ?: query);
    if (fixed) CFRelease(fixed);
    return status;
}

// MARK: Symbol rebinding (SGRebind)

static const SGRebinding SGKeychainRebindings[] = {
    { "SecItemAdd", (void *)SGItemAdd },
    { "SecItemCopyMatching", (void *)SGItemCopyMatching },
    { "SecItemUpdate", (void *)SGItemUpdate },
    { "SecItemDelete", (void *)SGItemDelete },
};

// MARK: App groups

static NSURL *SGPrivateGroupFolder(NSString *group) {
    NSURL *library = [[NSFileManager defaultManager] URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *folder = [[library URLByAppendingPathComponent:@"SGAppGroups" isDirectory:YES]
                     URLByAppendingPathComponent:group isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:folder withIntermediateDirectories:YES attributes:nil error:nil];
    return folder;
}

%hook NSFileManager
- (NSURL *)containerURLForSecurityApplicationGroupIdentifier:(NSString *)group {
    return group.length ? SGPrivateGroupFolder(group) : %orig(group);
}
%end

// MARK: TestFlight nag

static BOOL SGIsTestFlightNag(UIViewController *vc) {
    if ([NSStringFromClass([vc class]) rangeOfString:@"TestFlight" options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    if ([vc isKindOfClass:[UIAlertController class]]) {
        UIAlertController *alert = (UIAlertController *)vc;
        NSString *text = [NSString stringWithFormat:@"%@ %@", alert.title ?: @"", alert.message ?: @""];
        if ([text rangeOfString:@"TestFlight" options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

%hook NSBundle
- (NSURL *)appStoreReceiptURL {
    NSURL *url = %orig;
    if ([url.lastPathComponent isEqualToString:@"sandboxReceipt"]) {
        return [[url URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"receipt"];
    }
    return url;
}
%end

%hook UIViewController
- (void)presentViewController:(UIViewController *)vc animated:(BOOL)animated completion:(void (^)(void))completion {
    if (vc && SGIsTestFlightNag(vc)) {
        if (completion) completion();
        return;
    }
    %orig(vc, animated, completion);
}
%end

%ctor {
    SGOrigItemAdd = (OSStatus (*)(CFDictionaryRef, CFTypeRef *))dlsym(RTLD_DEFAULT, "SecItemAdd");
    SGOrigItemCopyMatching = (OSStatus (*)(CFDictionaryRef, CFTypeRef *))dlsym(RTLD_DEFAULT, "SecItemCopyMatching");
    SGOrigItemUpdate = (OSStatus (*)(CFDictionaryRef, CFDictionaryRef))dlsym(RTLD_DEFAULT, "SecItemUpdate");
    SGOrigItemDelete = (OSStatus (*)(CFDictionaryRef))dlsym(RTLD_DEFAULT, "SecItemDelete");
    if (SGOrigItemAdd && SGOrigItemCopyMatching && SGOrigItemUpdate && SGOrigItemDelete) {
        SGRebindSymbols(SGKeychainRebindings, sizeof(SGKeychainRebindings) / sizeof(SGKeychainRebindings[0]));
    }
    %init;
}

// For the simulator harness
extern "C" int SGKeychainRewriteCount(void) {
    return __atomic_load_n(&SGKeychainRewrites, __ATOMIC_RELAXED);
}
