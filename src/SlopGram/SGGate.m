#import "SGGate.h"
#import "SGEngine.h"
#import "SGOverlayView.h"
#import "SGSound.h"
#import "SGLog.h"
#import <objc/runtime.h>
#import <objc/message.h>

static const void *kWatcherKey = &kWatcherKey;
static const void *kWantsPlayKey = &kWantsPlayKey;
static const void *kWantsMuteKey = &kWantsMuteKey;
static const void *kRefusedAtKey = &kRefusedAtKey;

// MARK: Watcher

@interface SGWatcher : NSObject
@property (nonatomic, weak) UIScrollView *scrollView;
@property (nonatomic) SGSurface surface;
@property (nonatomic) NSInteger maxIndex;
@property (nonatomic, strong) SGOverlayView *overlay;
@property (nonatomic) BOOL igWantsScroll;
@property (nonatomic) BOOL blocking;
@property (nonatomic) BOOL onScreen;
@property (nonatomic) BOOL hasExit;
@property (nonatomic) NSInteger kindIndex;
@property (nonatomic) CFTimeInterval kindSince;
@property (nonatomic) NSInteger openIndex;      // the reel the viewer opened on
@property (nonatomic) NSInteger chatAdmitted;   // 0 undecided, 1 within today's chat reels, -1 not
@property (nonatomic) NSInteger lastKind;
@property (nonatomic) BOOL wouldBlock;          // what's on it isn't unlocked: keep it quiet
// Fresh piles: Instagram jumping back up or swapping the reels makes what comes next cost again
@property (nonatomic) NSInteger lastIndex;      // page index on the last tick
@property (nonatomic) CFTimeInterval lastPan;   // the user's finger last moved it
@property (nonatomic) CFTimeInterval lowerUntil;  // until then maxIndex follows the index down
@property (nonatomic) CFTimeInterval pileChargedAt;
@property (nonatomic) BOOL pileFresh;           // a refresh was paid for and nothing counted since
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *pks;  // reel seen at each index
@end

@implementation SGWatcher
- (void)dealloc {
    [_overlay removeFromSuperview];
}
- (void)userPanned:(UIPanGestureRecognizer *)pan {
    self.lastPan = CACurrentMediaTime();
}
@end

static NSHashTable<SGWatcher *> *SGWatchers(void) {
    static NSHashTable *table;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        table = [NSHashTable weakObjectsHashTable];
    });
    return table;
}

// Players and audio renderers get touched from Instagram's media threads, so these two
// tables are only used under @synchronized(table)
static NSHashTable<AVPlayer *> *SGPlayers(void) {
    static NSHashTable *table;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        table = [NSHashTable weakObjectsHashTable];
    });
    return table;
}

static NSHashTable<AVSampleBufferAudioRenderer *> *SGRenderers(void) {
    static NSHashTable *table;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        table = [NSHashTable weakObjectsHashTable];
    });
    return table;
}

static NSArray *SGAll(NSHashTable *table) {
    @synchronized (table) {
        return table.allObjects;
    }
}

static void SGTrack(NSHashTable *table, id object) {
    @synchronized (table) {
        [table addObject:object];
    }
}

static BOOL SGMediaBlocked = NO;   // a SlopGram screen is up: video paused and muted
static BOOL SGSoundBlocked = NO;   // nothing is unlocked for what's on screen: muted
static BOOL SGOwesResume = NO;     // players were paused for a screen and haven't been restarted
static BOOL SGUntouchedOnTop = NO; // a story, chat or the camera is what you're looking at
static BOOL SGPausingInternally = NO;
static BOOL SGSettingScroll = NO;
static BOOL SGTicking = NO;
static CFTimeInterval SGColdHiddenSince[2] = { 0, 0 };   // per SGCold

// MARK: Geometry helpers

static BOOL SGIsEligible(UIScrollView *sv, SGSurface surface) {
    UIWindow *window = sv.window;
    if (!window) return NO;
    if (surface == SGSurfaceFeed) return YES;
    // Only full-screen pagers count as reels, not little previews
    return sv.bounds.size.height >= window.bounds.size.height * 0.6 && sv.bounds.size.width >= window.bounds.size.width * 0.8;
}

static UIViewController *SGViewControllerFor(UIView *view);

static BOOL SGIsOnScreen(UIScrollView *sv) {
    UIWindow *window = sv.window;
    if (!window || window.hidden || !sv.superview) return NO;
    for (UIView *view = sv; view; view = view.superview) {
        if (view.hidden || view.alpha < 0.01) return NO;
    }

    CGRect rect = [sv convertRect:sv.bounds toView:window];
    CGRect visible = CGRectIntersection(rect, window.bounds);
    if (CGRectIsNull(visible) || visible.size.width * visible.size.height < rect.size.width * rect.size.height * 0.5) return NO;

    // Something presented on top (stories, comments sheet...) means we're not what the user sees.
    // Chrome Instagram layers over the pager is fine: anything inside our own controller tree counts.
    UIView *hit = [window hitTest:CGPointMake(CGRectGetMidX(visible), CGRectGetMidY(visible)) withEvent:nil];
    if (!hit || [hit isDescendantOfView:sv.superview]) return YES;
    UIViewController *root = SGViewControllerFor(sv);
    while (root.parentViewController) root = root.parentViewController;
    return root.isViewLoaded && [hit isDescendantOfView:root.view];
}

static NSInteger SGPageIndex(UIScrollView *sv, SGSurface surface) {
    CGFloat height = sv.bounds.size.height;
    if (height < 1) return 0;
    CGFloat y = sv.contentOffset.y + sv.adjustedContentInset.top;
    return surface == SGSurfaceReels ? (NSInteger)llround(y / height) : (NSInteger)floor(y / height);
}

// Bottom edge of the story tray (first horizontally scrolling strip near the top of the feed)
static CGFloat SGTrayClearance(UIScrollView *sv) {
    if (![sv isKindOfClass:[UICollectionView class]]) return 0;
    UICollectionView *cv = (UICollectionView *)sv;
    CGFloat best = 0;

    for (UICollectionViewCell *cell in cv.visibleCells) {
        CGRect frame = [cv convertRect:cell.bounds fromView:cell];
        CGFloat top = frame.origin.y - cv.contentOffset.y;
        if (top > cv.bounds.size.height * 0.35 || CGRectGetMaxY(frame) - cv.contentOffset.y <= 0) continue;

        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:cell];
        while (queue.count) {
            UIView *view = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if ([view isKindOfClass:[UIScrollView class]] && view != cv) {
                UIScrollView *inner = (UIScrollView *)view;
                if (inner.contentSize.width > inner.bounds.size.width + 1 && inner.bounds.size.height > 40) {
                    CGRect innerFrame = [cv convertRect:inner.bounds fromView:inner];
                    best = MAX(best, CGRectGetMaxY(innerFrame) - cv.contentOffset.y);
                }
            }
            if (queue.count < 400) [queue addObjectsFromArray:view.subviews];
        }
    }
    return MIN(best, cv.bounds.size.height * 0.45);
}

// MARK: Leaving a reels viewer

static UIViewController *SGViewControllerFor(UIView *view) {
    for (UIResponder *responder = view; responder; responder = responder.nextResponder) {
        if ([responder isKindOfClass:[UIViewController class]]) return (UIViewController *)responder;
    }
    return nil;
}

// Returns a block that closes the viewer this scroll view lives in, or nil for tab roots
static void (^SGExitAction(UIScrollView *sv))(void) {
    UIViewController *vc = SGViewControllerFor(sv);
    if (!vc) return nil;

    UIViewController *child = vc;
    while (child.parentViewController && ![child.parentViewController isKindOfClass:[UINavigationController class]]) {
        child = child.parentViewController;
    }
    UINavigationController *nav = (UINavigationController *)child.parentViewController;
    if ([nav isKindOfClass:[UINavigationController class]] && nav.topViewController == child && nav.viewControllers.count > 1) {
        __weak UINavigationController *weakNav = nav;
        return ^{ [weakNav popViewControllerAnimated:YES]; };
    }

    if (vc.tabBarController) return nil;
    for (UIViewController *p = vc; p; p = p.parentViewController) {
        if (p.presentingViewController && p.presentingViewController.presentedViewController == p) {
            __weak UIViewController *weakP = p;
            return ^{ [weakP dismissViewControllerAnimated:YES completion:nil]; };
        }
    }
    return nil;
}

// MARK: Whose reel is this

// Your own reels (profile, trial reels, insights, archive) are never limited. Reels you saved
// skip the cold start and cost nothing; only a lock covers them. The reel someone sent you in a
// chat is never limited either, five a day; whatever Instagram chains after it is.
typedef NS_ENUM(NSInteger, SGReelKind) {
    SGReelKindPending,  // Instagram hasn't filled the cell in yet
    SGReelKindOther,
    SGReelKindSaved,
    SGReelKindOwn,
    SGReelKindChat
};

// Calls an object-returning getter if there is one. Instagram's models are read through the
// runtime, so a renamed property just means "don't know", never a crash.
static id SGGet(id object, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if (!object || ![object respondsToSelector:sel]) return nil;
    NSMethodSignature *signature = [object methodSignatureForSelector:sel];
    if (signature.numberOfArguments != 2 || signature.methodReturnType[0] != '@') return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(object, sel);
    } @catch (__unused id e) {
        return nil;
    }
}

static NSString *SGPk(id object) {
    id pk = SGGet(object, @"pk");
    if ([pk isKindOfClass:[NSNumber class]]) return [pk stringValue];
    return [pk isKindOfClass:[NSString class]] && [pk length] ? pk : nil;
}

// IGMedia, or a list item wrapping one
static id SGUnwrapMedia(id item) {
    if (SGGet(item, @"user") || SGGet(item, @"owner")) return item;
    return SGGet(item, @"media") ?: SGGet(item, @"video") ?: item;
}

// The reels viewer controller keeps the IGMedia list it pages through (Instagram 452)
static UIViewController *SGReelsController(UIScrollView *sv) {
    for (UIViewController *vc = SGViewControllerFor(sv); vc; vc = vc.parentViewController) {
        if ([vc respondsToSelector:NSSelectorFromString(@"mediaList")] || [vc respondsToSelector:NSSelectorFromString(@"currentPlaybackMedia")]) return vc;
    }
    return nil;
}

static UICollectionViewCell *SGCenterCell(UIScrollView *sv) {
    if (![sv isKindOfClass:[UICollectionView class]]) return nil;
    CGPoint center = CGPointMake(CGRectGetMidX(sv.bounds), CGRectGetMidY(sv.bounds));
    for (UICollectionViewCell *cell in ((UICollectionView *)sv).visibleCells) {
        if (CGRectContainsPoint(cell.frame, center)) return cell;
    }
    return nil;
}

// The media on the reel in the middle of the pager. Video cells know their media pk; photo
// cells hold the IGMedia itself.
static id SGCurrentMedia(UIViewController *vc, UICollectionViewCell *cell) {
    NSArray *list = SGGet(vc, @"mediaList");
    if (![list isKindOfClass:[NSArray class]]) list = nil;

    NSMutableArray<UIView *> *queue = cell ? [NSMutableArray arrayWithObject:cell] : [NSMutableArray array];
    for (NSInteger seen = 0; queue.count && seen < 60; seen++) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];

        id pk = SGGet(view, @"mediaPk");
        if ([pk isKindOfClass:[NSString class]] && [pk length]) {
            for (id item in list) {
                id media = SGUnwrapMedia(item);
                if ([pk isEqualToString:SGPk(media) ?: @""] || [pk isEqualToString:SGPk(item) ?: @""]) return media;
            }
            break;
        }
        id media = SGGet(view, @"media");
        Ivar ivar = media ? NULL : class_getInstanceVariable([view class], "_media");
        if (ivar && ivar_getTypeEncoding(ivar)[0] == '@') media = object_getIvar(view, ivar);
        if (media && SGPk(media)) return media;

        [queue addObjectsFromArray:view.subviews];
    }

    id current = SGGet(vc, @"currentPlaybackMedia");
    return current ? SGUnwrapMedia(current) : nil;
}

// Which reel a cell shows, read from the cell alone (the controller's "current" media can lag
// behind when Instagram swaps the reels)
static NSString *SGCellPk(UICollectionViewCell *cell) {
    NSMutableArray<UIView *> *queue = cell ? [NSMutableArray arrayWithObject:cell] : [NSMutableArray array];
    for (NSInteger seen = 0; queue.count && seen < 60; seen++) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        id pk = SGGet(view, @"mediaPk");
        if ([pk isKindOfClass:[NSString class]] && [pk length]) return pk;
        id media = SGGet(view, @"media");
        Ivar ivar = media ? NULL : class_getInstanceVariable([view class], "_media");
        if (ivar && ivar_getTypeEncoding(ivar)[0] == '@') media = object_getIvar(view, ivar);
        NSString *mediaPk = SGPk(media);
        if (mediaPk) return mediaPk;
        [queue addObjectsFromArray:view.subviews];
    }
    return nil;
}

static NSString *SGMyPk(NSArray *holders) {
    for (id holder in holders) {
        id session = SGGet(holder, @"userSession");
        NSString *pk = SGPk(session) ?: SGPk(SGGet(session, @"user"));
        if (pk) return pk;
    }
    return nil;
}

// 1 saved, 0 not, -1 can't tell
static int SGSavedFlag(id media) {
    id flag = SGGet(media, @"hasViewerSaved");
    if ([flag respondsToSelector:@selector(boolValue)]) return [flag boolValue] ? 1 : 0;
    id collections = SGGet(media, @"savedCollectionIds");
    if ([collections isKindOfClass:[NSArray class]] && [collections count]) return 1;
    return -1;
}

static void SGCollectControllers(UIViewController *vc, NSMutableArray *out) {
    if (!vc || out.count > 40) return;
    [out addObject:vc];
    for (UIViewController *child in vc.childViewControllers) SGCollectControllers(child, out);
}

// The screen the viewer was opened from: the one right under it in the navigation stack, or
// whatever presented it
static void SGOpenedFrom(UIScrollView *sv, BOOL *own, BOOL *saved, BOOL *chat) {
    UIViewController *child = SGViewControllerFor(sv);
    while (child.parentViewController && ![child.parentViewController isKindOfClass:[UINavigationController class]]) {
        child = child.parentViewController;
    }
    NSMutableArray<UIViewController *> *from = [NSMutableArray array];
    UINavigationController *nav = (UINavigationController *)child.parentViewController;
    NSUInteger index = [nav isKindOfClass:[UINavigationController class]] ? [nav.viewControllers indexOfObject:child] : NSNotFound;
    if (index != NSNotFound && index > 0) {
        SGCollectControllers(nav.viewControllers[index - 1], from);
    } else {
        UIViewController *root = child;
        while (root.parentViewController) root = root.parentViewController;
        UIViewController *presenter = root.presentingViewController;
        if ([presenter isKindOfClass:[UITabBarController class]]) presenter = ((UITabBarController *)presenter).selectedViewController;
        if ([presenter isKindOfClass:[UINavigationController class]]) presenter = ((UINavigationController *)presenter).topViewController;
        SGCollectControllers(presenter, from);
    }

    for (UIViewController *vc in from) {
        NSString *name = NSStringFromClass([vc class]);
        for (NSString *marker in @[@"SeeAllTrials", @"CreatorActivationTrial", @"Insights", @"Archive", @"ProfessionalDashboard", @"SelfProfile"]) {
            if ([name containsString:marker]) *own = YES;
        }
        for (NSString *marker in @[@"Saved", @"SaveCollection", @"SaveHome"]) {
            if ([name containsString:marker]) *saved = YES;
        }
        // A chat, its replies, or the chat's shared media
        for (NSString *marker in @[@"IGDirectThread", @"IGDirectLightweightThread", @"IGDirectRepliesThread", @"IGDirectAggregatedMedia"]) {
            if ([name containsString:marker]) *chat = YES;
        }
    }
}

// Opened from a chat: *chatKey says which reel this is (its pk, or the viewer when unknown)
static SGReelKind SGReelKindOf(UIScrollView *sv, NSString **chatKey) {
    UIViewController *vc = SGReelsController(sv);
    UICollectionViewCell *cell = SGCenterCell(sv);
    id media = SGCurrentMedia(vc, cell);
    NSString *me = SGMyPk(@[vc ?: NSNull.null, cell ?: NSNull.null, sv.window ?: NSNull.null]);
    BOOL fromOwn = NO, fromSaved = NO, fromChat = NO;
    SGOpenedFrom(sv, &fromOwn, &fromSaved, &fromChat);
    if (fromChat && chatKey) *chatKey = SGPk(media) ?: [NSString stringWithFormat:@"viewer-%p", vc ?: (id)sv];

    if (media) {
        // Who posted it beats where it was opened from: a viewer opened on your profile can
        // still chain into other people's reels
        NSString *owner = SGPk(SGGet(media, @"user") ?: SGGet(media, @"owner"));
        if (owner && me) {
            if ([owner isEqualToString:me]) return SGReelKindOwn;
        } else if (fromOwn) {
            return SGReelKindOwn;
        }
        int saved = SGSavedFlag(media);
        if (saved == 1 || (saved == -1 && fromSaved)) return SGReelKindSaved;
        return SGReelKindOther;
    }

    NSString *source = SGGet(vc, @"sourceProfileUserID");
    if (fromOwn || (me && [source isKindOfClass:[NSString class]] && [source isEqualToString:me])) return SGReelKindOwn;
    if (fromSaved) return SGReelKindSaved;
    return vc ? SGReelKindPending : SGReelKindOther;
}

// MARK: Sound elsewhere

static UIWindow *SGKeyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) return window;
        }
    }
    return nil;
}

// Reels or the feed is open for scrolling
static BOOL SGUnlocked(void) {
    SGEngine *engine = [SGEngine shared];
    return engine.state == SGGameStateFree && ([engine coldStartServedFor:SGColdReels] || [engine coldStartServedFor:SGColdFeed]);
}

typedef NS_ENUM(NSInteger, SGScreen) {
    SGScreenOther,
    SGScreenGated,      // Reels or the feed, under SlopGram's rules
    SGScreenUntouched,  // a story, a chat, the camera, a call: never paused or silenced
    SGScreenBrowsing    // a profile's posts, Explore, search...: silent until something is unlocked
};

static NSString *const SGScreenNames[] = { @"other", @"gated", @"untouched", @"browsing" };

// What you're actually looking at: walk up from whatever is under the middle of the screen. The
// first screen with a name decides, and reaching Reels or the feed first means it's theirs. A
// story can sit inside the same container as the feed, so this beats "is the feed on screen".
static SGScreen SGScreenOnTop(NSString **nameOut) {
    UIWindow *window = SGKeyWindow();
    if (!window) return SGScreenOther;

    static NSArray *untouched, *browsing;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        untouched = @[@"Story", @"Stories", @"Direct", @"Inbox", @"Thread", @"Camera", @"Creation", @"Composer", @"Capture",
                      @"Editor", @"Gallery", @"Picker", @"Upload", @"Live", @"RTC", @"Call"];
        browsing = @[@"ContextualFeed", @"Feed", @"Explore", @"Profile", @"Search", @"Discovery", @"AudioPage", @"Sundial", @"Clips", @"Grid"];
    });
    NSArray *gated = [SGWatchers().allObjects valueForKey:@"scrollView"];

    UIView *hit = [window hitTest:CGPointMake(CGRectGetMidX(window.bounds), CGRectGetMidY(window.bounds)) withEvent:nil];
    for (UIResponder *responder = hit; responder; responder = responder.nextResponder) {
        if ([responder isKindOfClass:[SGOverlayView class]] || [gated containsObject:responder]) return SGScreenGated;
        if (![responder isKindOfClass:[UIViewController class]]) continue;
        // Containers say nothing about what's showing
        if ([responder isKindOfClass:[UITabBarController class]] || responder == window.rootViewController) break;

        UIViewController *vc = (UIViewController *)responder;
        for (UIScrollView *sv in gated) {
            if ([sv isKindOfClass:[UIScrollView class]] && sv.window == window && vc.isViewLoaded && [sv isDescendantOfView:vc.view]) return SGScreenGated;
        }
        NSString *name = NSStringFromClass([vc class]);
        if (nameOut) *nameOut = name;
        for (NSString *marker in untouched) {
            if ([name containsString:marker]) return SGScreenUntouched;
        }
        for (NSString *marker in browsing) {
            if ([name containsString:marker]) return SGScreenBrowsing;
        }
    }
    return SGScreenOther;
}

// MARK: Gate

@implementation SGGate

+ (void)startTimerIfNeeded {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SGLog(@"--- SlopGram started in %@ %@", NSBundle.mainBundle.bundleIdentifier,
              [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
        NSTimer *timer = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *t) {
            [SGGate tickAll];
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];

        [[NSNotificationCenter defaultCenter] addObserverForName:SGEngineDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
            if ([NSThread isMainThread] && !SGTicking) [SGGate tickAll];
            else dispatch_async(dispatch_get_main_queue(), ^{ [SGGate tickAll]; });
        }];
    });
}

+ (void)attachScrollView:(UIScrollView *)scrollView surface:(SGSurface)surface {
    if (!scrollView) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [SGGate attachScrollView:scrollView surface:surface]; });
        return;
    }
    if (objc_getAssociatedObject(scrollView, kWatcherKey)) return;

    SGWatcher *watcher = [SGWatcher new];
    watcher.scrollView = scrollView;
    watcher.surface = surface;
    watcher.igWantsScroll = scrollView.scrollEnabled;
    watcher.kindIndex = NSIntegerMin;
    watcher.openIndex = NSIntegerMin;
    watcher.lastIndex = NSIntegerMin;
    watcher.pks = [NSMutableDictionary dictionary];
    [scrollView.panGestureRecognizer addTarget:watcher action:@selector(userPanned:)];
    // Opening a reel counts as watching it; the feed's first screen is free
    watcher.maxIndex = surface == SGSurfaceReels ? -1 : SGPageIndex(scrollView, surface);
    objc_setAssociatedObject(scrollView, kWatcherKey, watcher, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [SGWatchers() addObject:watcher];

    [self startTimerIfNeeded];
    // The whole pass, so sound is settled before the first frame plays
    if (SGTicking) [self tick:watcher];
    else [self tickAll];
}

+ (BOOL)scrollView:(UIScrollView *)scrollView wantsScrollEnabled:(BOOL)enabled {
    SGWatcher *watcher = objc_getAssociatedObject(scrollView, kWatcherKey);
    if (!watcher || SGSettingScroll) return enabled;
    watcher.igWantsScroll = enabled;
    return watcher.blocking ? NO : enabled;
}

+ (void)reelsRefreshedIn:(id)controller {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [SGGate reelsRefreshedIn:controller]; });
        return;
    }
    UIView *root = [controller isKindOfClass:[UIViewController class]] && [controller isViewLoaded] ? [controller view] : nil;
    SGEngine *engine = [SGEngine shared];
    CFTimeInterval now = CACurrentMediaTime();
    for (SGWatcher *watcher in SGWatchers().allObjects) {
        UIScrollView *sv = watcher.scrollView;
        if (watcher.surface != SGSurfaceReels || !sv) continue;
        if (root && ![sv isDescendantOfView:root]) continue;

        // Whatever comes now costs again, even where you'd already been
        watcher.lowerUntil = now + 3;
        watcher.maxIndex = MIN(watcher.maxIndex, SGPageIndex(sv, watcher.surface));

        // The fresh pile itself costs a reel: once per refresh (Instagram can call more than one
        // of these for one tap), and only while you're freely scrolling other people's reels
        BOOL counting = watcher.onScreen && !watcher.overlay && watcher.lastKind == SGReelKindOther &&
                        engine.state == SGGameStateFree && engine.coldStartServed;
        if (counting && now - watcher.pileChargedAt > 2) {
            watcher.pileChargedAt = now;
            watcher.pileFresh = YES;
            [watcher.pks removeAllObjects];
            [engine registerUnit];
        }
        SGLog(@"reels refreshed by %@: %@", NSStringFromClass([controller class]), counting ? @"charged a reel" : @"not counting");
    }
}

// Instagram jumping back up on its own (the Reels or Home icon tapped again, a refresh) hands
// you a fresh pile: for a moment the high-water mark follows you down, so what comes next costs
// again. Going back up with your own finger to rewatch stays free.
+ (void)noteJumps:(SGWatcher *)watcher index:(NSInteger)index {
    UIScrollView *sv = watcher.scrollView;
    CFTimeInterval now = CACurrentMediaTime();
    if (sv.isTracking || sv.isDragging || sv.isDecelerating) watcher.lastPan = now;
    BOOL yourFinger = now - watcher.lastPan < 0.8;
    if (watcher.lastIndex != NSIntegerMin && index < watcher.lastIndex && !yourFinger) {
        watcher.lowerUntil = now + 3;
        SGLog(@"%@ jumped back %ld -> %ld on its own", watcher.surface == SGSurfaceReels ? @"reels" : @"feed", (long)watcher.lastIndex, (long)index);
    }
    if (now < watcher.lowerUntil) watcher.maxIndex = MIN(watcher.maxIndex, index);
    watcher.lastIndex = index;
}

// Instagram swapping the reels under you (pull to refresh, or a refresh nothing told us about):
// a different reel where you'd already been is a new one, and so is everything after it
+ (void)noteReel:(SGWatcher *)watcher index:(NSInteger)index {
    if (watcher.surface != SGSurfaceReels) return;
    // Give Instagram a moment to fill a cell in after paging
    if (CACurrentMediaTime() - watcher.kindSince < 0.6) return;
    NSString *pk = SGCellPk(SGCenterCell(watcher.scrollView));
    if (!pk) return;
    NSString *before = watcher.pks[@(index)];
    if (before && ![before isEqualToString:pk]) {
        SGLog(@"reels swapped at %ld (%@)", (long)index, watcher.pileFresh ? @"already paid" : @"counts");
        [watcher.pks removeAllObjects];
        if (watcher.pileFresh) watcher.pileFresh = NO;   // that refresh was already paid for
        else watcher.maxIndex = MIN(watcher.maxIndex, index - 1);
    }
    watcher.pks[@(index)] = pk;
}

// MARK: Ticking

+ (SGReelKind)kindFor:(SGWatcher *)watcher {
    if (watcher.surface != SGSurfaceReels) return SGReelKindOther;
    UIScrollView *sv = watcher.scrollView;
    NSInteger index = SGPageIndex(sv, watcher.surface);
    if (index != watcher.kindIndex) {
        watcher.kindIndex = index;
        watcher.kindSince = CACurrentMediaTime();
    }
    if (watcher.openIndex == NSIntegerMin) watcher.openIndex = index;
    NSString *chatKey = nil;
    SGReelKind kind = SGReelKindOf(sv, &chatKey);
    // Still can't tell after a moment (an ad, a renamed property): treat it like anyone's reel
    if (kind == SGReelKindPending && CACurrentMediaTime() - watcher.kindSince > 0.6) kind = SGReelKindOther;

    // The reel that was sent to you, decided once per opening. Re-opening it later is free.
    if (chatKey && index == watcher.openIndex && (kind == SGReelKindOther || kind == SGReelKindSaved)) {
        if (watcher.chatAdmitted == 0) watcher.chatAdmitted = [[SGEngine shared] admitChatReel:chatKey] ? 1 : -1;
        if (watcher.chatAdmitted == 1) kind = SGReelKindChat;
    }
    watcher.lastKind = kind;
    return kind;
}

+ (SGOverlayMode)lockModeFor:(SGSurface)surface {
    if (surface == SGSurfaceFeed) return SGOverlayModeFeedLocked;
    return [SGEngine shared].lockReason == SGLockReasonFreeze ? SGOverlayModeFrozen : SGOverlayModeLocked;
}

+ (SGOverlayMode)desiredModeFor:(SGSurface)surface kind:(SGReelKind)kind {
    SGEngine *engine = [SGEngine shared];
    if (kind == SGReelKindOwn || kind == SGReelKindChat) return SGOverlayModeNone;
    // Locked is locked: no point sitting through a cold start first
    if (engine.state == SGGameStateLocked) return [self lockModeFor:surface];
    if (kind == SGReelKindSaved) return SGOverlayModeNone;

    // Reels and the feed each have their own wait
    if (surface == SGSurfaceFeed && ![engine coldStartServedFor:SGColdFeed]) return SGOverlayModeFeedColdStart;
    if (surface == SGSurfaceReels && ![engine coldStartServedFor:SGColdReels]) return SGOverlayModeColdStart;

    return engine.state == SGGameStateSpinPending ? SGOverlayModeRoulette : SGOverlayModeNone;
}

+ (void)tickAll {
    if (SGTicking) return;
    SGTicking = YES;
    NSString *topName = nil;
    SGScreen top = SGScreenOnTop(&topName);
    SGUntouchedOnTop = top == SGScreenUntouched;
    BOOL block = NO, quiet = NO, gatedOnScreen = NO;
    BOOL coldVisible[2] = { NO, NO };
    for (SGWatcher *watcher in SGWatchers().allObjects) {
        [self tick:watcher];
        if (!watcher.onScreen) continue;
        gatedOnScreen = YES;
        if (watcher.overlay) block = YES;
        if (watcher.wouldBlock) quiet = YES;
        if (watcher.overlay.mode == SGOverlayModeColdStart) coldVisible[SGColdReels] = YES;
        if (watcher.overlay.mode == SGOverlayModeFeedColdStart) coldVisible[SGColdFeed] = YES;
    }
    SGTicking = NO;
    if (!gatedOnScreen && !SGUnlocked() && top == SGScreenBrowsing) quiet = YES;
    [self setMediaBlocked:block quiet:quiet];
    [self logTop:top name:topName gated:gatedOnScreen block:block quiet:quiet];
    [self logAudio];
    // Restart what a screen paused only once you're looking at Reels or the feed and it's open,
    // never because you went off to a story or a chat with the reels still paused behind
    if (!block) [self resumeAll:gatedOnScreen && !quiet];

    // A cold start clock only runs while you sit and look at it. Switch tabs, back out of a
    // shared reel, open a story: a second away and that clock starts over.
    SGEngine *engine = [SGEngine shared];
    for (SGCold cold = SGColdReels; cold <= SGColdFeed; cold++) {
        if (coldVisible[cold] || [engine coldStartServedFor:cold]) {
            SGColdHiddenSince[cold] = 0;
        } else if (SGColdHiddenSince[cold] == 0) {
            SGColdHiddenSince[cold] = CACurrentMediaTime();
        } else if (CACurrentMediaTime() - SGColdHiddenSince[cold] > 1.0) {
            [engine coldStartAbandonedFor:cold];
        }
    }
}

// Diagnostics: one line whenever what SlopGram decides changes
+ (void)logTop:(SGScreen)top name:(NSString *)name gated:(BOOL)gated block:(BOOL)block quiet:(BOOL)quiet {
    static NSString *last;
    SGEngine *e = [SGEngine shared];
    NSMutableArray *modes = [NSMutableArray array];
    for (SGWatcher *watcher in SGWatchers().allObjects) {
        if (!watcher.onScreen) continue;
        [modes addObject:[NSString stringWithFormat:@"%@:%ld/%@", watcher.surface == SGSurfaceReels ? @"reels" : @"feed",
                          (long)(watcher.overlay ? watcher.overlay.mode : SGOverlayModeNone),
                          watcher.surface == SGSurfaceReels ? @[@"pending", @"other", @"saved", @"own", @"chat"][watcher.lastKind] : @"-"]];
    }
    NSString *line = [NSString stringWithFormat:@"top=%@(%@) gated=%d [%@] block=%d quiet=%d state=%ld cold=%d/%d",
                      SGScreenNames[top], name ?: @"-", gated, [modes componentsJoinedByString:@" "], block, quiet,
                      (long)e.state, [e coldStartServedFor:SGColdReels], [e coldStartServedFor:SGColdFeed]];
    if ([line isEqualToString:last]) return;
    last = line;
    SGLog(@"%@", line);
}

// Diagnostics: what's making sound, at most every two seconds and only when it changes
+ (void)logAudio {
    static CFTimeInterval lastAt;
    static NSString *last;
    if (CACurrentMediaTime() - lastAt < 2) return;
    NSInteger players = 0, playing = 0, audiblePlayers = 0, renderers = 0, audibleRenderers = 0;
    for (AVPlayer *player in SGAll(SGPlayers())) {
        players++;
        if (player.rate > 0) playing++;
        if (player.rate > 0 && !player.muted) audiblePlayers++;
    }
    for (AVSampleBufferAudioRenderer *renderer in SGAll(SGRenderers())) {
        renderers++;
        if (!renderer.muted) audibleRenderers++;
    }
    NSString *line = [NSString stringWithFormat:@"audio: players=%ld playing=%ld audible=%ld renderers=%ld audible=%ld queues=%ld audible=%ld",
                      (long)players, (long)playing, (long)audiblePlayers, (long)renderers, (long)audibleRenderers,
                      (long)SGSoundQueueCount(), (long)SGSoundAudibleQueueCount()];
    if ([line isEqualToString:last]) return;
    last = line;
    lastAt = CACurrentMediaTime();
    SGLog(@"%@", line);
}

+ (void)setBlocking:(BOOL)blocking watcher:(SGWatcher *)watcher {
    UIScrollView *sv = watcher.scrollView;
    if (watcher.blocking == blocking) {
        if (blocking && sv.scrollEnabled) {
            SGSettingScroll = YES;
            sv.scrollEnabled = NO;
            SGSettingScroll = NO;
        }
        return;
    }
    watcher.blocking = blocking;
    SGSettingScroll = YES;
    sv.scrollEnabled = blocking ? NO : watcher.igWantsScroll;
    SGSettingScroll = NO;
}

+ (void)removeOverlay:(SGWatcher *)watcher {
    SGOverlayView *overlay = watcher.overlay;
    if (!overlay) return;
    watcher.overlay = nil;
    [UIView animateWithDuration:0.3 animations:^{
        overlay.alpha = 0;
    } completion:^(BOOL finished) {
        [overlay removeFromSuperview];
    }];
}

+ (void)tick:(SGWatcher *)watcher {
    UIScrollView *sv = watcher.scrollView;
    if (!sv) return;
    SGEngine *engine = [SGEngine shared];

    if (!SGIsEligible(sv, watcher.surface)) {
        watcher.onScreen = NO;
        watcher.wouldBlock = NO;
        return;
    }

    BOOL onScreen = !SGUntouchedOnTop && SGIsOnScreen(sv);
    watcher.onScreen = onScreen;
    NSInteger index = SGPageIndex(sv, watcher.surface);
    [self noteJumps:watcher index:index];
    SGReelKind kind = [self kindFor:watcher];
    // Until Instagram has filled the reel in, it's quiet if it would turn out to be covered
    watcher.wouldBlock = [self desiredModeFor:watcher.surface kind:kind == SGReelKindPending ? SGReelKindOther : kind] != SGOverlayModeNone;
    // Decide once Instagram has filled the reel in, so your own reels don't flash a screen
    if (kind == SGReelKindPending && !watcher.overlay) return;
    SGOverlayMode want = [self desiredModeFor:watcher.surface kind:kind];

    if (watcher.overlay.busy) {
        watcher.overlay.onScreen = onScreen;
        return;
    }

    if (want == SGOverlayModeNone) {
        [self removeOverlay:watcher];
        [self setBlocking:NO watcher:watcher];

        // Your own, saved and chat reels don't count
        if (onScreen && kind != SGReelKindOther) {
            watcher.maxIndex = MAX(watcher.maxIndex, index);
        } else if (onScreen && engine.state == SGGameStateFree) {
            [self noteReel:watcher index:index];
            while (index > watcher.maxIndex && engine.state == SGGameStateFree) {
                watcher.maxIndex += 1;
                watcher.pileFresh = NO;
                [engine registerUnit];
            }
            watcher.maxIndex = MAX(watcher.maxIndex, index);
            // That reel ended the run: cover it now, not on the next tick
            if (engine.state != SGGameStateFree) {
                [self tick:watcher];
                [self setMediaBlocked:watcher.overlay != nil];
            }
        }
        return;
    }

    UIView *container = sv.superview;
    if (!container) return;

    SGOverlayView *overlay = watcher.overlay;
    if (!overlay || overlay.superview != container) {
        [overlay removeFromSuperview];
        overlay = [[SGOverlayView alloc] initWithFrame:sv.frame];
        __weak SGWatcher *weakWatcher = watcher;
        overlay.spinFinished = ^{
            SGWatcher *strongWatcher = weakWatcher;
            if (strongWatcher) [SGGate tick:strongWatcher];
        };
        [container insertSubview:overlay aboveSubview:sv];
        watcher.overlay = overlay;
        watcher.hasExit = NO;
    }

    BOOL underTray = want == SGOverlayModeFeedLocked || want == SGOverlayModeFeedColdStart;
    if (underTray && overlay.mode != SGOverlayModeFeedLocked && overlay.mode != SGOverlayModeFeedColdStart) {
        // Back to the top so the story tray stays in reach
        [sv setContentOffset:CGPointMake(sv.contentOffset.x, -sv.adjustedContentInset.top) animated:YES];
    }
    [overlay setMode:want animated:YES];
    [self setBlocking:YES watcher:watcher];

    CGRect frame = sv.frame;
    if (underTray) {
        CGFloat clearance = SGTrayClearance(sv);
        frame.origin.y += clearance;
        frame.size.height -= clearance;
    }
    if (!CGRectEqualToRect(overlay.frame, frame)) overlay.frame = frame;

    if (watcher.surface == SGSurfaceReels) {
        void (^exit)(void) = SGExitAction(sv);
        if ((exit != nil) != watcher.hasExit) {
            watcher.hasExit = exit != nil;
            overlay.exitHandler = exit ? ^{
                void (^fresh)(void) = SGExitAction(sv);
                if (fresh) fresh();
            } : nil;
        }
    }

    overlay.onScreen = onScreen;
    // Pause video the moment a screen goes up, not on the next pass
    if (onScreen && !SGMediaBlocked) [self setMediaBlocked:YES];
}

// MARK: Video

static BOOL SGWantsPlay(AVPlayer *player) {
    return [objc_getAssociatedObject(player, kWantsPlayKey) boolValue];
}

static void SGSetWantsPlay(AVPlayer *player, BOOL wants) {
    objc_setAssociatedObject(player, kWantsPlayKey, @(wants), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

+ (BOOL)player:(AVPlayer *)player mayPlayAtRate:(float)rate {
    if (rate <= 0) {
        if (!SGPausingInternally) SGSetWantsPlay(player, NO);
        return YES;
    }
    SGTrack(SGPlayers(), player);
    SGSetWantsPlay(player, YES);
    if (SGSoundBlocked && !player.muted) [self muteMedia:player];
    if (SGMediaBlocked) {
        SGOwesResume = YES;
        objc_setAssociatedObject(player, kRefusedAtKey, @(CACurrentMediaTime()), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return !SGMediaBlocked;
}

+ (void)playerPaused:(AVPlayer *)player {
    if (!SGPausingInternally) SGSetWantsPlay(player, NO);
}

// Sound: anything that plays audio stays muted until what you're looking at is unlocked, and
// Instagram's own attempts to unmute are remembered and applied once it is.
static BOOL SGMutingInternally = NO;

+ (BOOL)media:(id)media wantsMuted:(BOOL)muted {
    if (SGMutingInternally) return muted;
    objc_setAssociatedObject(media, kWantsMuteKey, @(muted), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // Track it now: a player muted here may only start playing after the sound is back
    if ([media isKindOfClass:[AVSampleBufferAudioRenderer class]]) SGTrack(SGRenderers(), media);
    else if ([media isKindOfClass:[AVPlayer class]]) SGTrack(SGPlayers(), media);
    return muted || SGSoundBlocked;
}

+ (void)audioRendererCreated:(AVSampleBufferAudioRenderer *)renderer {
    SGTrack(SGRenderers(), renderer);
    if (SGSoundBlocked) [self muteMedia:renderer];
}

+ (void)muteMedia:(id)media {
    // Remember what Instagram had, the first time only
    if (!objc_getAssociatedObject(media, kWantsMuteKey)) {
        objc_setAssociatedObject(media, kWantsMuteKey, @([media isMuted]), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    SGMutingInternally = YES;
    [media setMuted:YES];
    SGMutingInternally = NO;
}

+ (void)unmuteMedia:(id)media {
    NSNumber *wanted = objc_getAssociatedObject(media, kWantsMuteKey);
    if (!wanted || [media isMuted] == wanted.boolValue) return;
    SGMutingInternally = YES;
    [media setMuted:wanted.boolValue];
    SGMutingInternally = NO;
}

// Between full passes, keep whatever quiet the last pass decided
+ (void)setMediaBlocked:(BOOL)blocked {
    [self setMediaBlocked:blocked quiet:SGSoundBlocked];
}

+ (void)setMediaBlocked:(BOOL)blocked quiet:(BOOL)quiet {
    SGMediaBlocked = blocked;
    SGSoundBlocked = quiet || blocked;
    // Instagram's own player
    SGSoundSetQuiet(SGSoundBlocked);

    // Every pass, so players that started (or were muted) since get caught too
    if (blocked) {
        [self pauseAll];
    } else if (SGSoundBlocked) {
        [self muteAll];
    } else {
        for (AVPlayer *player in SGAll(SGPlayers())) [self unmuteMedia:player];
        for (AVSampleBufferAudioRenderer *renderer in SGAll(SGRenderers())) [self unmuteMedia:renderer];
    }
}

// Players a screen paused come back only when asked to; one Instagram started a moment ago,
// just as you left a covered screen, always does
+ (void)resumeAll:(BOOL)paused {
    BOOL all = paused && SGOwesResume;
    if (all) SGOwesResume = NO;
    CFTimeInterval now = CACurrentMediaTime();
    for (AVPlayer *player in SGAll(SGPlayers())) {
        if (!SGWantsPlay(player) || player.rate != 0) continue;
        NSNumber *refused = objc_getAssociatedObject(player, kRefusedAtKey);
        if (!all && !(refused && now - refused.doubleValue < 1.0)) continue;
        objc_setAssociatedObject(player, kRefusedAtKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [player play];
    }
}

+ (void)muteAll {
    for (AVPlayer *player in SGAll(SGPlayers())) {
        if (!player.muted) [self muteMedia:player];
    }
    for (AVSampleBufferAudioRenderer *renderer in SGAll(SGRenderers())) {
        if (!renderer.muted) [self muteMedia:renderer];
    }
}

+ (void)pauseAll {
    SGPausingInternally = YES;
    for (AVPlayer *player in SGAll(SGPlayers())) {
        if (!player.muted) [self muteMedia:player];
        if (player.rate != 0) {
            [player pause];
            SGOwesResume = YES;
        }
    }
    SGPausingInternally = NO;
    for (AVSampleBufferAudioRenderer *renderer in SGAll(SGRenderers())) {
        if (!renderer.muted) [self muteMedia:renderer];
    }
}

// MARK: Testing

+ (NSArray<NSDictionary *> *)debugSnapshot {
    NSMutableArray *out = [NSMutableArray array];
    for (SGWatcher *watcher in SGWatchers().allObjects) {
        UIScrollView *sv = watcher.scrollView;
        if (!sv) continue;
        [out addObject:@{
            @"surface": watcher.surface == SGSurfaceReels ? @"reels" : @"feed",
            @"mode": @(watcher.overlay ? watcher.overlay.mode : SGOverlayModeNone),
            @"onScreen": @(watcher.onScreen),
            @"scrollEnabled": @(sv.scrollEnabled),
            @"maxIndex": @(watcher.maxIndex),
            @"index": @(SGPageIndex(sv, watcher.surface)),
            @"hasExit": @(watcher.hasExit),
            @"kind": watcher.surface == SGSurfaceReels ? @[@"pending", @"other", @"saved", @"own", @"chat"][watcher.lastKind] : @"other",
            @"overlayFrame": watcher.overlay ? NSStringFromCGRect(watcher.overlay.frame) : @"-",
        }];
    }
    NSMutableArray *rates = [NSMutableArray array];
    NSInteger audible = 0;
    for (AVPlayer *player in SGAll(SGPlayers())) {
        [rates addObject:@(player.rate)];
        if (!player.muted) audible++;
    }
    for (AVSampleBufferAudioRenderer *renderer in SGAll(SGRenderers())) {
        if (!renderer.muted) audible++;
    }
    audible += SGSoundAudibleQueueCount();
    [out addObject:@{ @"mediaBlocked": @(SGMediaBlocked), @"soundBlocked": @(SGSoundBlocked), @"playerRates": rates, @"audible": @(audible),
                      @"renderers": @(SGAll(SGRenderers()).count), @"queues": @(SGSoundQueueCount()),
                      @"audibleQueues": @(SGSoundAudibleQueueCount()) }];
    return out;
}

@end
