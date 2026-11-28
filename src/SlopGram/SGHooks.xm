// SlopGram's hooks into Instagram. Kept tiny on purpose: everything else lives in SGGate,
// SGEngine and SGOverlayView, which the simulator harness runs as-is.
//
// The internal generator only needs the Objective-C runtime, so this exact file is also
// compiled into the harness, where stand-in classes carry the same names.
%config(generator=internal)

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import "SGGate.h"

@interface IGUnifiedVideoCollectionView : UIScrollView
@end

@interface IGSundialFeedViewController : UIViewController
@end

@interface IGMainFeedListAdapterDataSource : NSObject
@end

// Every full-screen reels pager: the Reels tab, reels opened from DMs, profiles and explore
%hook IGUnifiedVideoCollectionView
- (void)didMoveToWindow {
    %orig;
    if (self.window) [SGGate attachScrollView:self surface:SGSurfaceReels];
}

- (void)setScrollEnabled:(BOOL)enabled {
    %orig([SGGate scrollView:self wantsScrollEnabled:enabled]);
}
%end

// Fresh reels: tapping the Reels icon again (Instagram 452), pull to refresh, and the other ways
// Instagram swaps the pile. SGGate also catches unhooked ones by watching the pager itself.
// The 452 methods' return types aren't known for sure, so these hand back whatever the
// original left in the return register: right for void, BOOL and objects alike.
%hook IGSundialFeedViewController
- (long)triggerRefreshFromTabTap {
    [SGGate reelsRefreshedIn:self];
    return %orig;
}

- (long)triggerPullToRefresh {
    [SGGate reelsRefreshedIn:self];
    return %orig;
}

- (long)clearLoadedFeedMediaAndRefresh {
    [SGGate reelsRefreshedIn:self];
    return %orig;
}

- (long)sundialViewerInteractionCoordinatorWantsSundialFeedRefresh {
    [SGGate reelsRefreshedIn:self];
    return %orig;
}

// Older Instagram
- (void)_refreshReelsWithParamsForNetworkRequest:(NSInteger)arg1 userDidPullToRefresh:(BOOL)arg2 {
    [SGGate reelsRefreshedIn:self];
    %orig(arg1, arg2);
}
%end

// The home feed's list adapter hands us its collection view
%hook IGMainFeedListAdapterDataSource
- (NSArray *)objectsForListAdapter:(id)adapter {
    NSArray *objects = %orig(adapter);
    if ([adapter respondsToSelector:@selector(collectionView)]) {
        id collectionView = [adapter valueForKey:@"collectionView"];
        if ([collectionView isKindOfClass:[UIScrollView class]]) {
            [SGGate attachScrollView:collectionView surface:SGSurfaceFeed];
        }
    }
    return objects;
}
%end

// No long-press previews: on Explore (and every other grid) they were an unlimited reels
// player in a pop-up. These three handlers answer both the old peek API and context menus
// (Instagram 452); answering nil means a long press does nothing.
%hook IGFeedPreviewHandler
- (id)previewingContext:(id)context viewControllerForLocation:(CGPoint)location { return nil; }
- (id)contextMenuInteraction:(id)interaction configurationForMenuAtLocation:(CGPoint)location { return nil; }
- (id)contextMenuConfigurationForCollectionViewCell:(id)cell collectionView:(id)collectionView viewController:(id)viewController location:(CGPoint)location { return nil; }
%end

%hook IGFeedPreviewingHandler
- (id)previewingContext:(id)context viewControllerForLocation:(CGPoint)location { return nil; }
- (id)contextMenuInteraction:(id)interaction configurationForMenuAtLocation:(CGPoint)location { return nil; }
- (id)contextMenuConfigurationForCollectionViewCell:(id)cell collectionView:(id)collectionView viewController:(id)viewController location:(CGPoint)location { return nil; }
%end

%hook IGFeedItemPreviewingHandler
- (id)previewingContext:(id)context viewControllerForLocation:(CGPoint)location { return nil; }
- (id)contextMenuInteraction:(id)interaction configurationForMenuAtLocation:(CGPoint)location { return nil; }
- (id)contextMenuConfigurationForCollectionViewCell:(id)cell collectionView:(id)collectionView viewController:(id)viewController location:(CGPoint)location { return nil; }
%end

// Keep video paused behind SlopGram's screens
%hook AVPlayer
- (void)play {
    if ([SGGate player:self mayPlayAtRate:1]) %orig;
}

- (void)setRate:(float)rate {
    if ([SGGate player:self mayPlayAtRate:rate]) %orig(rate);
}

- (void)playImmediatelyAtRate:(float)rate {
    if ([SGGate player:self mayPlayAtRate:rate]) %orig(rate);
}

- (void)pause {
    [SGGate playerPaused:self];
    %orig;
}

- (void)setMuted:(BOOL)muted {
    %orig([SGGate media:self wantsMuted:muted]);
}
%end

// Reels sound mostly goes through Meta's own engine, not AVPlayer: mute that too
%hook AVSampleBufferAudioRenderer
- (instancetype)init {
    self = %orig;
    if (self) [SGGate audioRendererCreated:self];
    return self;
}

- (void)setMuted:(BOOL)muted {
    %orig([SGGate media:self wantsMuted:muted]);
}
%end
