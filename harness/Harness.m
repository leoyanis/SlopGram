// SlopLab: a stand-in Instagram for the simulator. It defines classes with the same names
// SGHooks.xm hooks (IGUnifiedVideoCollectionView, IGSundialFeedViewController,
// IGMainFeedListAdapterDataSource) so the real hooks + gate + engine + overlay run unchanged.
// Launch with -SGAutotest <scenario> to have it drive itself and log what happened.
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>
#import <Security/Security.h>
#import <dlfcn.h>
#import "SGEngine.h"
#import "SGGate.h"
#import "SGOverlayView.h"
#import "SGSound.h"
#import <AudioToolbox/AudioToolbox.h>

// Stands in for Instagram's "update on TestFlight" screen
@interface SLTestFlightUpdateNudgeViewController : UIViewController
@end
@implementation SLTestFlightUpdateNudgeViewController
@end

extern int SGKeychainRewriteCount(void);

// MARK: Logging

static NSString *SLLogPath(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"sglog.txt"];
}

static CFTimeInterval SLStart;

static void SLLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void SLLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *line = [NSString stringWithFormat:@"%7.2f %@\n", CACurrentMediaTime() - SLStart, message];
    NSLog(@"[SlopLab] %@", message);
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:SLLogPath()];
    if (!handle) {
        [line writeToFile:SLLogPath() atomically:NO encoding:NSUTF8StringEncoding error:nil];
        return;
    }
    [handle seekToEndOfFile];
    [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    [handle closeFile];
}

static NSURL *SLVideoURL(void) {
    return [[NSBundle mainBundle] URLForResource:@"sample" withExtension:@"mp4"];
}

static UIColor *SLHue(NSInteger i, CGFloat s, CGFloat b) {
    return [UIColor colorWithHue:fmod(i * 0.137, 1.0) saturation:s brightness:b alpha:1];
}

// Instagram's own player (FNF) plays sound through an AudioQueue; this one plays silence
static void SLQueueRefill(void *user, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    memset(buffer->mAudioData, 0, buffer->mAudioDataBytesCapacity);
    buffer->mAudioDataByteSize = buffer->mAudioDataBytesCapacity;
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

static AudioQueueRef SLNewPlayingQueue(void) {
    AudioStreamBasicDescription format = { 44100, kAudioFormatLinearPCM, kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                           4, 1, 4, 2, 16, 0 };
    AudioQueueRef queue = NULL;
    if (AudioQueueNewOutput(&format, SLQueueRefill, NULL, NULL, NULL, 0, &queue) != noErr) return NULL;
    for (int i = 0; i < 2; i++) {
        AudioQueueBufferRef buffer;
        AudioQueueAllocateBuffer(queue, 8820, &buffer);
        SLQueueRefill(NULL, queue, buffer);
    }
    AudioQueueSetParameter(queue, kAudioQueueParam_Volume, 1.0);
    AudioQueueStart(queue, NULL);
    return queue;
}

// MARK: Stand-ins for Instagram's models (just the fields SlopGram reads)

@interface SLUser : NSObject
@property (nonatomic, copy) NSString *pk;
@end
@implementation SLUser
@end

@interface SLMedia : NSObject
@property (nonatomic, copy) NSString *pk;
@property (nonatomic, strong) SLUser *user;
@property (nonatomic, strong) NSNumber *hasViewerSaved;
@end
@implementation SLMedia
@end

@interface SLUserSession : NSObject
@property (nonatomic, strong) SLUser *user;
@end
@implementation SLUserSession
@end

static NSString *const SLMyPk = @"1000";

static SLUserSession *SLSession(void) {
    static SLUserSession *session;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        session = [SLUserSession new];
        session.user = [SLUser new];
        session.user.pk = SLMyPk;
    });
    return session;
}

// `count` reels posted by `owner`, then other people's reels
static NSArray<SLMedia *> *SLMediaList(NSString *owner, NSInteger count, NSNumber *saved) {
    static NSInteger next = 1;
    NSMutableArray *list = [NSMutableArray array];
    for (NSInteger i = 0; i < 500; i++) {
        SLMedia *media = [SLMedia new];
        media.pk = [NSString stringWithFormat:@"%ld", (long)next++];
        media.user = [SLUser new];
        media.user.pk = i < count ? owner : [NSString stringWithFormat:@"%ld", (long)(2000 + i)];
        media.hasViewerSaved = i < count ? saved : @NO;
        [list addObject:media];
    }
    return list;
}

// MARK: Stand-ins for Instagram's classes

@interface IGUnifiedVideoCollectionView : UICollectionView
// The driver scrolls with setContentOffset; this makes a scroll look like a finger dragging
@property (nonatomic) BOOL slFakeDrag;
@end
@implementation IGUnifiedVideoCollectionView
- (BOOL)isDragging {
    return self.slFakeDrag || [super isDragging];
}
@end

@interface SLReelCell : UICollectionViewCell
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) AVSampleBufferAudioRenderer *audio;
@property (nonatomic) AudioQueueRef queue;
@property (nonatomic, strong) UILabel *label;
@property (nonatomic, copy) NSString *mediaPk;
@end

@implementation SLReelCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        // Reels have sound, and Instagram's own engine plays some of it through a renderer
        _player = [AVPlayer playerWithURL:SLVideoURL()];
        _player.muted = NO;
        _player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
        _audio = [AVSampleBufferAudioRenderer new];
        _queue = SLNewPlayingQueue();
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(loop:) name:AVPlayerItemDidPlayToEndTimeNotification object:_player.currentItem];
        _playerLayer = [AVPlayerLayer playerLayerWithPlayer:_player];
        _playerLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        _playerLayer.opacity = 0.55;
        [self.contentView.layer addSublayer:_playerLayer];

        _label = [UILabel new];
        _label.font = [UIFont systemFontOfSize:44 weight:UIFontWeightHeavy];
        _label.textColor = UIColor.whiteColor;
        _label.textAlignment = NSTextAlignmentCenter;
        [self.contentView addSubview:_label];

        UIStackView *ufi = [[UIStackView alloc] init];
        ufi.axis = UILayoutConstraintAxisVertical;
        ufi.spacing = 22;
        for (NSString *name in @[@"heart", @"bubble.right", @"paperplane"]) {
            UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:name withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:26]]];
            icon.tintColor = UIColor.whiteColor;
            [ufi addArrangedSubview:icon];
        }
        ufi.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:ufi];
        [NSLayoutConstraint activateConstraints:@[
            [ufi.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16],
            [ufi.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-140],
        ]];
    }
    return self;
}
- (void)loop:(NSNotification *)note {
    [self.player seekToTime:kCMTimeZero];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.playerLayer.frame = self.contentView.bounds;
    self.label.frame = self.contentView.bounds;
}
@end

@interface IGSundialFeedViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, strong) IGUnifiedVideoCollectionView *pager;
@property (nonatomic, copy) NSString *headerTitle;
@property (nonatomic) NSInteger refreshes;
@property (nonatomic, copy) NSArray<SLMedia *> *mediaList;
@property (nonatomic, copy) NSString *sourceProfileUserID;
@property (nonatomic, copy) NSString *reelName;
- (SLUserSession *)userSession;
- (void)_refreshReelsWithParamsForNetworkRequest:(NSInteger)arg1 userDidPullToRefresh:(BOOL)arg2;
- (void)triggerRefreshFromTabTap;
- (void)slNewPileJumping:(BOOL)toTop;
@end

@implementation IGSundialFeedViewController

- (instancetype)init {
    if ((self = [super init])) {
        _mediaList = SLMediaList(nil, 0, nil);
    }
    return self;
}

- (SLUserSession *)userSession {
    return SLSession();
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;

    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    layout.scrollDirection = UICollectionViewScrollDirectionVertical;
    layout.minimumLineSpacing = 0;
    _pager = [[IGUnifiedVideoCollectionView alloc] initWithFrame:self.view.bounds collectionViewLayout:layout];
    _pager.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _pager.pagingEnabled = YES;
    _pager.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _pager.dataSource = self;
    _pager.delegate = self;
    _pager.showsVerticalScrollIndicator = NO;
    [_pager registerClass:[SLReelCell class] forCellWithReuseIdentifier:@"reel"];
    UIRefreshControl *refresh = [UIRefreshControl new];
    refresh.tintColor = UIColor.whiteColor;
    [refresh addTarget:self action:@selector(pulled:) forControlEvents:UIControlEventValueChanged];
    _pager.refreshControl = refresh;

    // Like Instagram: the pager sits in a container, with an invisible full-screen layer on top
    UIView *stage = [[UIView alloc] initWithFrame:self.view.bounds];
    stage.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [stage addSubview:_pager];
    [self.view addSubview:stage];
    UIView *chrome = [[UIView alloc] initWithFrame:self.view.bounds];
    chrome.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    chrome.backgroundColor = [UIColor colorWithWhite:0 alpha:0.001];
    [self.view addSubview:chrome];

    // Header sits above the pager, like Instagram's
    UIView *header = [UIView new];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:header];
    UILabel *title = [UILabel new];
    title.text = self.headerTitle ?: @"Reels";
    title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    title.textColor = UIColor.whiteColor;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:title];
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [header.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [header.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [header.heightAnchor constraintEqualToConstant:48],
        [title.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [title.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:56],
    ]];
    if (self.navigationController.viewControllers.firstObject != self) {
        UIButton *back = [UIButton buttonWithType:UIButtonTypeSystem];
        [back setImage:[UIImage systemImageNamed:@"chevron.left" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
        back.tintColor = UIColor.whiteColor;
        back.translatesAutoresizingMaskIntoConstraints = NO;
        [back addTarget:self action:@selector(back) forControlEvents:UIControlEventTouchUpInside];
        [header addSubview:back];
        [NSLayoutConstraint activateConstraints:@[
            [back.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
            [back.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:12],
            [back.widthAnchor constraintEqualToConstant:40],
            [back.heightAnchor constraintEqualToConstant:40],
        ]];
    } else {
        title.text = @"Reels";
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:YES animated:NO];
}

- (void)back {
    [self.navigationController popViewControllerAnimated:YES];
}

- (void)pulled:(UIRefreshControl *)control {
    [self _refreshReelsWithParamsForNetworkRequest:0 userDidPullToRefresh:YES];
    [control endRefreshing];
}

// A fresh pile of other people's reels
- (void)newPile {
    self.refreshes += 1;
    if (!self.reelName) self.mediaList = SLMediaList(nil, 0, nil);
    [self.pager reloadData];
}

// Older Instagram's pull to refresh
- (void)_refreshReelsWithParamsForNetworkRequest:(NSInteger)arg1 userDidPullToRefresh:(BOOL)arg2 {
    [self newPile];
    [self.pager setContentOffset:CGPointZero animated:NO];
}

// Instagram 452: the Reels icon tapped while on Reels scrolls up and loads fresh reels
- (void)triggerRefreshFromTabTap {
    [self newPile];
    [self.pager setContentOffset:CGPointZero animated:YES];
}

// Instagram swapping the reels through some path SlopGram doesn't hook
- (void)slNewPileJumping:(BOOL)toTop {
    [self newPile];
    if (toTop) [self.pager setContentOffset:CGPointZero animated:NO];
}

- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return 500;
}

- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)layout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    return collectionView.bounds.size;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    SLReelCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"reel" forIndexPath:indexPath];
    NSInteger n = indexPath.item + self.refreshes * 1000;
    cell.contentView.backgroundColor = SLHue(n, 0.75, 0.55);
    SLMedia *media = indexPath.item < (NSInteger)self.mediaList.count ? self.mediaList[indexPath.item] : nil;
    cell.mediaPk = media.pk;
    BOOL mine = [media.user.pk isEqual:SLMyPk] || (!self.mediaList && self.reelName);
    cell.label.text = [NSString stringWithFormat:@"%@ %ld", mine || media.hasViewerSaved.boolValue ? self.reelName : @"Reel", (long)indexPath.item + 1];
    return cell;
}

- (void)collectionView:(UICollectionView *)collectionView willDisplayCell:(SLReelCell *)cell forItemAtIndexPath:(NSIndexPath *)indexPath {
    [cell.player play];
}

- (void)collectionView:(UICollectionView *)collectionView didEndDisplayingCell:(SLReelCell *)cell forItemAtIndexPath:(NSIndexPath *)indexPath {
    [cell.player pause];
}

@end

// IGListKit-shaped adapter + Instagram's feed data source
@interface SLListAdapter : NSObject
@property (nonatomic, weak) UICollectionView *collectionView;
@end
@implementation SLListAdapter
@end

@interface IGMainFeedListAdapterDataSource : NSObject
- (NSArray *)objectsForListAdapter:(id)adapter;
@end
@implementation IGMainFeedListAdapterDataSource
- (NSArray *)objectsForListAdapter:(id)adapter {
    return @[@"tray", @"posts"];
}
@end

// MARK: Story viewer (must keep working while the feed is locked)

@interface SLStoryViewController : UIViewController
@property (nonatomic, strong) AVPlayer *player;
@property (nonatomic) AudioQueueRef queue;
@end

@implementation SLStoryViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.35 green:0.12 blue:0.45 alpha:1];
    _player = [AVPlayer playerWithURL:SLVideoURL()];
    _player.muted = NO;
    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:_player];
    layer.frame = self.view.bounds;
    layer.opacity = 0.6;
    [self.view.layer addSublayer:layer];
    UILabel *label = [UILabel new];
    label.text = @"Story";
    label.font = [UIFont systemFontOfSize:40 weight:UIFontWeightHeavy];
    label.textColor = UIColor.whiteColor;
    [label sizeToFit];
    label.center = CGPointMake(self.view.bounds.size.width / 2, 160);
    [self.view addSubview:label];
    [self.view addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(close)]];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.player play];
    if (!self.queue) self.queue = SLNewPlayingQueue();
}
- (void)close {
    [self.player pause];
    if (self.queue) AudioQueueDispose(self.queue, true);
    self.queue = NULL;
    if (self.parentViewController) {
        [self willMoveToParentViewController:nil];
        [self.view removeFromSuperview];
        [self removeFromParentViewController];
    } else {
        [self dismissViewControllerAnimated:YES completion:nil];
    }
}
@end

// MARK: Feed

@interface SLTrayCell : UICollectionViewCell <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, strong) UICollectionView *strip;
@property (nonatomic, copy) void (^onTap)(void);
@end

@implementation SLTrayCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
        layout.scrollDirection = UICollectionViewScrollDirectionHorizontal;
        layout.itemSize = CGSizeMake(76, 96);
        layout.minimumLineSpacing = 10;
        layout.sectionInset = UIEdgeInsetsMake(0, 12, 0, 12);
        _strip = [[UICollectionView alloc] initWithFrame:self.contentView.bounds collectionViewLayout:layout];
        _strip.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _strip.backgroundColor = UIColor.clearColor;
        _strip.showsHorizontalScrollIndicator = NO;
        _strip.dataSource = self;
        _strip.delegate = self;
        [_strip registerClass:[UICollectionViewCell class] forCellWithReuseIdentifier:@"s"];
        [self.contentView addSubview:_strip];
    }
    return self;
}
- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section { return 12; }
- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    UICollectionViewCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"s" forIndexPath:indexPath];
    for (UIView *v in cell.contentView.subviews) [v removeFromSuperview];
    UIView *ring = [[UIView alloc] initWithFrame:CGRectMake(5, 4, 66, 66)];
    ring.layer.cornerRadius = 33;
    ring.layer.borderWidth = 3;
    ring.layer.borderColor = [UIColor colorWithRed:0.95 green:0.3 blue:0.5 alpha:1].CGColor;
    UIView *dot = [[UIView alloc] initWithFrame:CGRectInset(ring.bounds, 5, 5)];
    dot.backgroundColor = SLHue(indexPath.item + 3, 0.5, 0.8);
    dot.layer.cornerRadius = dot.bounds.size.width / 2;
    [ring addSubview:dot];
    [cell.contentView addSubview:ring];
    UILabel *name = [[UILabel alloc] initWithFrame:CGRectMake(0, 76, 76, 16)];
    name.text = @[@"you", @"alex", @"mara", @"teo", @"ines", @"luca", @"ana", @"rob", @"iza", @"dan", @"eli", @"sam"][indexPath.item];
    name.font = [UIFont systemFontOfSize:12];
    name.textAlignment = NSTextAlignmentCenter;
    [cell.contentView addSubview:name];
    return cell;
}
- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    if (self.onTap) self.onTap();
}
@end

@interface SLPostCell : UICollectionViewCell
@property (nonatomic, strong) UILabel *name;
@property (nonatomic, strong) UIView *media;
@end

@implementation SLPostCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        UIView *avatar = [[UIView alloc] initWithFrame:CGRectMake(12, 10, 34, 34)];
        avatar.layer.cornerRadius = 17;
        avatar.backgroundColor = UIColor.systemGray4Color;
        [self.contentView addSubview:avatar];
        _name = [[UILabel alloc] initWithFrame:CGRectMake(56, 10, 240, 34)];
        _name.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
        [self.contentView addSubview:_name];
        _media = [UIView new];
        [self.contentView addSubview:_media];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    self.media.frame = CGRectMake(0, 54, w, w * 1.1);
}
@end

@interface SLFeedViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout>
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) IGMainFeedListAdapterDataSource *dataSource;
@property (nonatomic, strong) SLListAdapter *adapter;
@end

@implementation SLFeedViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Instagram";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    layout.minimumLineSpacing = 8;
    _collectionView = [[UICollectionView alloc] initWithFrame:self.view.bounds collectionViewLayout:layout];
    _collectionView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    _collectionView.backgroundColor = UIColor.systemBackgroundColor;
    _collectionView.dataSource = self;
    _collectionView.delegate = self;
    [_collectionView registerClass:[SLTrayCell class] forCellWithReuseIdentifier:@"tray"];
    [_collectionView registerClass:[SLPostCell class] forCellWithReuseIdentifier:@"post"];
    [self.view addSubview:_collectionView];

    _dataSource = [IGMainFeedListAdapterDataSource new];
    _adapter = [SLListAdapter new];
    _adapter.collectionView = _collectionView;
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.dataSource objectsForListAdapter:self.adapter];
}
- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)cv { return 2; }
- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section { return section == 0 ? 1 : 300; }
- (CGSize)collectionView:(UICollectionView *)cv layout:(UICollectionViewLayout *)layout sizeForItemAtIndexPath:(NSIndexPath *)indexPath {
    CGFloat w = cv.bounds.size.width;
    return indexPath.section == 0 ? CGSizeMake(w, 104) : CGSizeMake(w, 54 + w * 1.1 + 60);
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0) {
        SLTrayCell *tray = [cv dequeueReusableCellWithReuseIdentifier:@"tray" forIndexPath:indexPath];
        __weak typeof(self) weakSelf = self;
        tray.onTap = ^{ [weakSelf openStory]; };
        return tray;
    }
    SLPostCell *post = [cv dequeueReusableCellWithReuseIdentifier:@"post" forIndexPath:indexPath];
    post.name.text = [NSString stringWithFormat:@"friend_%ld", (long)indexPath.item + 1];
    post.media.backgroundColor = SLHue(indexPath.item + 40, 0.45, 0.85);
    return post;
}
- (void)openStory {
    SLStoryViewController *story = [SLStoryViewController new];
    story.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:story animated:YES completion:nil];
}
// Some Instagram builds lay the story viewer over everything inside the app's own container
// instead of presenting it
- (SLStoryViewController *)openStoryInline {
    UIViewController *root = self.tabBarController;
    SLStoryViewController *story = [SLStoryViewController new];
    [root addChildViewController:story];
    story.view.frame = root.view.bounds;
    [root.view addSubview:story.view];
    [story didMoveToParentViewController:root];
    [story beginAppearanceTransition:YES animated:NO];
    [story endAppearanceTransition];
    return story;
}
@end

// MARK: DMs

// Same name as Instagram's chat screen; SlopGram reads it as "opened from a chat"
@interface IGDirectThreadViewController : UIViewController
@end
@implementation IGDirectThreadViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:NO];
}
@end

@interface SLInboxViewController : UITableViewController
// Opens the chat, then the reel in it. Same media = the same reel opened again.
- (void)openReelFrom:(NSString *)who media:(NSArray<SLMedia *> *)media;
@end

@implementation SLInboxViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Messages";
    [self.tableView registerClass:[UITableViewCell class] forCellReuseIdentifier:@"c"];
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section { return 6; }
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"c" forIndexPath:indexPath];
    cell.textLabel.text = [NSString stringWithFormat:@"%@ sent a reel", @[@"alex", @"mara", @"teo", @"ines", @"luca", @"ana"][indexPath.row]];
    cell.imageView.image = [UIImage systemImageNamed:@"play.rectangle.fill"];
    return cell;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tv deselectRowAtIndexPath:indexPath animated:YES];
    [self openReelFrom:[tv cellForRowAtIndexPath:indexPath].textLabel.text];
}
- (void)openReelFrom:(NSString *)who {
    [self openReelFrom:who media:nil];
}
- (void)openReelFrom:(NSString *)who media:(NSArray<SLMedia *> *)media {
    [self.navigationController popToRootViewControllerAnimated:NO];
    IGDirectThreadViewController *chat = [IGDirectThreadViewController new];
    chat.title = [who componentsSeparatedByString:@" "].firstObject;
    chat.hidesBottomBarWhenPushed = YES;
    [self.navigationController pushViewController:chat animated:NO];
    IGSundialFeedViewController *viewer = [IGSundialFeedViewController new];
    viewer.headerTitle = who;
    if (media) viewer.mediaList = media;
    viewer.hidesBottomBarWhenPushed = YES;
    [self.navigationController pushViewController:viewer animated:YES];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:NO];
}
@end

// MARK: Profile: your own reels, trial reels, saved

// Same names as Instagram's trial reels list and saved collection; SlopGram reads them
// as "where this viewer was opened from"
@interface IGSundialSeeAllTrialsViewController : UIViewController
@end
@implementation IGSundialSeeAllTrialsViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Trial reels";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
}
@end

@interface IGSavedSundialCollectionViewController : UIViewController
@end
@implementation IGSavedSundialCollectionViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Saved";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
}
@end

@interface SLProfileViewController : UIViewController
@property (nonatomic, strong) AVPlayer *player;   // a video post on the profile, with sound
@end

@implementation SLProfileViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"you";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    _player = [AVPlayer playerWithURL:SLVideoURL()];
    _player.muted = NO;
    _player.actionAtItemEnd = AVPlayerActionAtItemEndNone;
    UIView *post = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, self.view.bounds.size.width)];
    post.center = CGPointMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds));
    post.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin | UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    AVPlayerLayer *layer = [AVPlayerLayer playerLayerWithPlayer:_player];
    layer.frame = post.bounds;
    [post.layer addSublayer:layer];
    [self.view addSubview:post];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setNavigationBarHidden:NO animated:NO];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.player play];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.player pause];
}
- (IGSundialFeedViewController *)viewer:(NSString *)name media:(NSArray *)media {
    IGSundialFeedViewController *viewer = [IGSundialFeedViewController new];
    viewer.headerTitle = name;
    viewer.reelName = name;
    viewer.mediaList = media;
    viewer.hidesBottomBarWhenPushed = YES;
    return viewer;
}
// Tap a reel on your grid: your 6 reels, then Instagram chains other people's
- (void)openOwnReels {
    IGSundialFeedViewController *viewer = [self viewer:@"Your reel" media:SLMediaList(SLMyPk, 6, @NO)];
    viewer.sourceProfileUserID = SLMyPk;
    [self.navigationController pushViewController:viewer animated:NO];
}
// Trial reels list, then a trial reel whose media SlopGram can't read
- (void)openTrialReels {
    UIViewController *list = [IGSundialSeeAllTrialsViewController new];
    [self.navigationController pushViewController:list animated:NO];
    [self.navigationController pushViewController:[self viewer:@"Trial reel" media:nil] animated:NO];
}
- (void)openSaved:(BOOL)withFlag {
    [self.navigationController pushViewController:[IGSavedSundialCollectionViewController new] animated:NO];
    [self.navigationController pushViewController:[self viewer:@"Saved" media:SLMediaList(@"3000", 500, withFlag ? @YES : nil)] animated:NO];
}
@end

// MARK: Long-press previews

// Same name and methods as the handler behind Explore's long-press preview. Unhooked, every one
// of these hands back a preview.
@interface IGFeedPreviewHandler : NSObject
@end
@implementation IGFeedPreviewHandler
- (id)previewingContext:(id)context viewControllerForLocation:(CGPoint)location { return [UIViewController new]; }
- (id)contextMenuInteraction:(id)interaction configurationForMenuAtLocation:(CGPoint)location {
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:nil];
}
- (id)contextMenuConfigurationForCollectionViewCell:(id)cell collectionView:(id)collectionView viewController:(id)viewController location:(CGPoint)location {
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:nil];
}
@end

// MARK: Autotest driver

@interface SLDriver : NSObject
@property (nonatomic, weak) UITabBarController *tabs;
@property (nonatomic, strong) NSMutableArray<NSString *> *failures;
@property (nonatomic, strong) NSMutableArray<NSString *> *passes;
@property (nonatomic) NSInteger lastReelsMode;
@property (nonatomic) NSInteger lastFeedMode;
@property (nonatomic) NSInteger lastState;
@end

@implementation SLDriver

- (void)check:(BOOL)ok what:(NSString *)what {
    if (ok) [self.passes addObject:what];
    else [self.failures addObject:what];
    SLLog(@"%@ %@", ok ? @"PASS" : @"FAIL", what);
}

- (void)snap:(NSString *)name {
    // Render in-process too: simctl screenshots lag when the machine is busy
    UIWindow *window = self.tabs.view.window;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithBounds:window.bounds];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [window drawViewHierarchyInRect:window.bounds afterScreenUpdates:NO];
    }];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    [UIImagePNGRepresentation(image) writeToFile:[docs stringByAppendingPathComponent:[NSString stringWithFormat:@"inapp-%@.png", name]] atomically:YES];
    SLLog(@"SNAP %@", name);
}

- (void)after:(NSTimeInterval)delay do:(void (^)(void))block {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

- (UINavigationController *)nav:(NSInteger)i {
    return self.tabs.viewControllers[i];
}

- (IGSundialFeedViewController *)frontReels {
    UIViewController *top = ((UINavigationController *)self.tabs.selectedViewController).topViewController;
    return [top isKindOfClass:[IGSundialFeedViewController class]] ? (IGSundialFeedViewController *)top : nil;
}

- (SLFeedViewController *)feed {
    return (SLFeedViewController *)[self nav:0].viewControllers.firstObject;
}

- (NSDictionary *)watcher:(NSString *)surface {
    for (NSDictionary *d in [SGGate debugSnapshot]) {
        if ([d[@"surface"] isEqual:surface] && [d[@"onScreen"] boolValue]) return d;
    }
    for (NSDictionary *d in [SGGate debugSnapshot]) {
        if ([d[@"surface"] isEqual:surface]) return d;
    }
    return nil;
}

- (NSDictionary *)media {
    return [SGGate debugSnapshot].lastObject;
}

- (SGOverlayView *)overlayIn:(UIView *)root {
    if ([root isKindOfClass:[SGOverlayView class]] && root.superview && root.alpha > 0.5) return (SGOverlayView *)root;
    for (UIView *sub in root.subviews.reverseObjectEnumerator) {
        SGOverlayView *found = [self overlayIn:sub];
        if (found) return found;
    }
    return nil;
}

- (NSString *)stateLine {
    SGEngine *e = [SGEngine shared];
    NSArray *states = @[@"free", @"spin", @"locked"];
    return [NSString stringWithFormat:@"state=%@ reason=%ld wins=%ld left=%ld seen=%ld cold=%@ feedcold=%@ chance=%.2f",
            states[e.state], (long)e.lockReason, (long)e.wins, (long)e.unitsLeft, (long)e.unitsSeen,
            e.coldStartServed ? @"served" : @"pending", [e coldStartServedFor:SGColdFeed] ? @"served" : @"pending", [e currentWinChance]];
}

- (void)watchTransitions {
    NSDictionary *reels = [self watcher:@"reels"];
    NSDictionary *feed = [self watcher:@"feed"];
    NSInteger reelsMode = [reels[@"mode"] integerValue];
    NSInteger feedMode = [feed[@"mode"] integerValue];
    NSArray *names = @[@"none", @"coldstart", @"roulette", @"locked", @"frozen", @"feedlocked", @"feedcold"];
    if (reelsMode != self.lastReelsMode) {
        SLLog(@"REELS overlay %@ -> %@  %@", names[self.lastReelsMode], names[reelsMode], [self stateLine]);
        self.lastReelsMode = reelsMode;
    }
    if (feedMode != self.lastFeedMode) {
        SLLog(@"FEED overlay %@ -> %@  %@", names[self.lastFeedMode], names[feedMode], [self stateLine]);
        self.lastFeedMode = feedMode;
    }
}

// Behave like a thumb: only scroll when the scroll view would accept a drag
- (BOOL)swipeReel {
    IGSundialFeedViewController *reels = [self frontReels];
    UIScrollView *pager = reels.pager;
    if (!pager) return NO;
    if (!pager.scrollEnabled) {
        SLLog(@"SWIPE blocked (reels)");
        return NO;
    }
    CGFloat h = pager.bounds.size.height;
    NSInteger page = (NSInteger)llround(pager.contentOffset.y / h);
    [pager setContentOffset:CGPointMake(0, (page + 1) * h) animated:YES];
    SLLog(@"SWIPE reels -> page %ld", (long)page + 2);
    return YES;
}

- (BOOL)swipeFeed {
    UIScrollView *cv = [self feed].collectionView;
    if (!cv.scrollEnabled) {
        SLLog(@"SWIPE blocked (feed)");
        return NO;
    }
    [cv setContentOffset:CGPointMake(0, cv.contentOffset.y + cv.bounds.size.height * 0.9) animated:YES];
    SLLog(@"SWIPE feed -> y=%.0f", cv.contentOffset.y);
    return YES;
}

typedef void (^SLStep)(void (^next)(void));

// Runs steps one after the other; each calls next when it's done
- (void)steps:(NSArray<SLStep> *)steps {
    if (!steps.count) return;
    NSArray *rest = [steps subarrayWithRange:NSMakeRange(1, steps.count - 1)];
    steps.firstObject(^{ [self steps:rest]; });
}

// Swipe `count` reels, then let the last one settle
- (void)swipeReels:(NSInteger)count then:(void (^)(void))next {
    if (count <= 0) {
        [self after:1.0 do:next];
        return;
    }
    [self swipeReel];
    [self after:0.9 do:^{ [self swipeReels:count - 1 then:next]; }];
}

- (void)swipeFeed:(NSInteger)count then:(void (^)(void))next {
    if (count <= 0) {
        [self after:1.0 do:next];
        return;
    }
    [self swipeFeed];
    [self after:0.9 do:^{ [self swipeFeed:count - 1 then:next]; }];
}

// A thumb dragging the reels back up
- (void)dragReelsBackTo:(NSInteger)page then:(void (^)(void))next {
    IGUnifiedVideoCollectionView *pager = [self frontReels].pager;
    pager.slFakeDrag = YES;
    [pager setContentOffset:CGPointMake(0, page * pager.bounds.size.height) animated:YES];
    SLLog(@"DRAG reels back to page %ld", (long)page + 1);
    [self after:0.7 do:^{
        pager.slFakeDrag = NO;
        [self after:1.2 do:next];
    }];
}

- (void)finish {
    SLLog(@"RESULT %@ passes=%lu failures=%lu %@", self.failures.count ? @"FAIL" : @"PASS",
          (unsigned long)self.passes.count, (unsigned long)self.failures.count, [self.failures componentsJoinedByString:@" | "]);
    SLLog(@"DONE");
}

- (void)run:(NSString *)scenario {
    self.failures = [NSMutableArray array];
    self.passes = [NSMutableArray array];
    SLLog(@"SCENARIO %@ seed=%ld scale=%.2f", scenario, (long)[[NSUserDefaults standardUserDefaults] integerForKey:@"SGSeed"], [SGEngine timeScale]);
    SLLog(@"%@", [self stateLine]);

    [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) { [self watchTransitions]; }];

    SEL selector = NSSelectorFromString([NSString stringWithFormat:@"scenario_%@", scenario]);
    if ([self respondsToSelector:selector]) {
        ((void (*)(id, SEL))objc_msgSend)(self, selector);
    } else {
        SLLog(@"unknown scenario");
        [self finish];
    }
}

// Waits until the condition holds (polling), then continues
- (void)waitFor:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout label:(NSString *)label then:(void (^)(BOOL ok))next {
    CFTimeInterval start = CACurrentMediaTime();
    __block NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        BOOL ok = condition();
        if (ok || CACurrentMediaTime() - start > timeout) {
            [t invalidate];
            if (!ok) SLLog(@"TIMEOUT waiting for %@", label);
            next(ok);
        }
    }];
    (void)timer;
}

// Keep swiping reels every `interval` until the engine stops being free; stops at the first gate
- (void)swipeReelsUntilGate:(NSTimeInterval)interval then:(void (^)(void))next {
    [NSTimer scheduledTimerWithTimeInterval:interval repeats:YES block:^(NSTimer *t) {
        // The engine decides the spin as the wheel starts turning, so watch for the wheel too
        BOOL wheel = [[self watcher:@"reels"][@"mode"] isEqual:@(SGOverlayModeRoulette)];
        if ([SGEngine shared].state != SGGameStateFree || wheel) {
            [t invalidate];
            next();
            return;
        }
        [self swipeReel];
    }];
}

// Swipes through every gate, letting the roulette play out, until locked
- (void)playReelsToLock:(void (^)(void))done {
    SGEngine *e = [SGEngine shared];
    [self swipeReelsUntilGate:1.0 then:^{
        if (![[self watcher:@"reels"][@"mode"] isEqual:@(SGOverlayModeRoulette)]) {
            done();
            return;
        }
        NSInteger round = e.wins;
        // The gate covers the reel synchronously, so these hold the instant the run ends
        [self check:[[self watcher:@"reels"][@"mode"] isEqual:@(SGOverlayModeRoulette)] what:@"wheel covers reels the instant the run ends"];
        [self check:[[self watcher:@"reels"][@"scrollEnabled"] boolValue] == NO what:@"reels scrolling blocked during roulette"];
        [self check:![self swipeReel] what:@"swipe refused during roulette"];
        [self check:[[self media][@"mediaBlocked"] boolValue] what:@"video paused during roulette"];
        [self check:[[self media][@"audible"] integerValue] == 0 what:@"sound muted during roulette"];
        [self snap:[NSString stringWithFormat:@"roulette-%ld", (long)round]];

        SGOverlayView *overlay = [self overlayIn:[self frontReels].view];
        [self waitFor:^BOOL{ return [@[@"spinning", @"result"] containsObject:overlay.accessibilityValue ?: @""]; } timeout:30 label:@"spin start" then:^(BOOL ok) {
            [self after:1.4 * [SGEngine timeScale] do:^{ [self snap:[NSString stringWithFormat:@"spinning-%ld", (long)round]]; }];
            [self waitFor:^BOOL{ return [overlay.accessibilityValue isEqual:@"result"]; } timeout:60 label:@"spin result" then:^(BOOL ok1) {
                [self snap:[NSString stringWithFormat:@"result-%ld", (long)round]];
                [self waitFor:^BOOL{ return ![[self watcher:@"reels"][@"mode"] isEqual:@(SGOverlayModeRoulette)]; } timeout:60 label:@"roulette to close" then:^(BOOL ok2) {
                    SLLog(@"after spin: %@", [self stateLine]);
                    if (e.state == SGGameStateFree) {
                        [self waitFor:^BOOL{ return [[self watcher:@"reels"][@"scrollEnabled"] boolValue]; } timeout:10 label:@"scroll back" then:^(BOOL ok3) {
                            [self check:ok3 what:@"scrolling back after a win"];
                            [self playReelsToLock:done];
                        }];
                    } else {
                        done();
                    }
                }];
            }];
        }];
    }];
}

// 1. The full reels loop: cold start, runs, roulette, lock, then the feed and stories while locked
- (void)scenario_reels {
    SGEngine *e = [SGEngine shared];
    self.tabs.selectedIndex = 1;
    [self after:1.2 do:^{
        NSDictionary *w = [self watcher:@"reels"];
        [self check:[w[@"mode"] isEqual:@(SGOverlayModeColdStart)] what:@"cold start screen on first Reels open"];
        [self check:![w[@"scrollEnabled"] boolValue] what:@"reels can't scroll during cold start"];
        [self check:[[self media][@"mediaBlocked"] boolValue] what:@"video paused during cold start"];
        [self check:[[self media][@"renderers"] integerValue] > 0 && [[self media][@"audible"] integerValue] == 0 what:@"sound muted during cold start"];
        [self check:[[self media][@"queues"] integerValue] > 0 && [[self media][@"audibleQueues"] integerValue] == 0 what:@"Instagram's own player muted during cold start"];
        [self check:[w[@"hasExit"] boolValue] == NO what:@"no exit button on the Reels tab itself"];
        [self check:![self swipeReel] what:@"swipe refused during cold start"];
        [self snap:@"coldstart"];

        CFTimeInterval coldStart = CACurrentMediaTime();
        NSTimeInterval expected = [e coldStartRemaining] * [SGEngine timeScale];
        [self waitFor:^BOOL{ return e.coldStartServed; } timeout:200 label:@"cold start" then:^(BOOL ok) {
            NSTimeInterval took = CACurrentMediaTime() - coldStart;
            SLLog(@"cold start finished %.1fs after the check (clock said %.1fs left)", took, expected);
            [self check:ok && took > expected - 0.5 && took < expected + 1.5 what:@"cold start lasts its full duration"];
            [self after:0.8 do:^{
                NSDictionary *w2 = [self watcher:@"reels"];
                [self check:[w2[@"mode"] isEqual:@(SGOverlayModeNone)] what:@"cold start screen gone"];
                [self check:[w2[@"scrollEnabled"] boolValue] what:@"reels scroll after cold start"];
                [self check:![[self media][@"mediaBlocked"] boolValue] what:@"video plays after cold start"];
                [self check:[[self media][@"audible"] integerValue] > 0 what:@"sound back after cold start"];
                [self check:[[self media][@"audibleQueues"] integerValue] > 0 what:@"Instagram's own player has sound after cold start"];
                [self check:e.unitsSeen == 1 what:@"first reel counted once"];
                [self snap:@"reels-free"];
                [self playReelsToLock:^{
                    [self afterLockChecks];
                }];
            }];
        }];
    }];
}

- (void)afterLockChecks {
    SGEngine *e = [SGEngine shared];
    // A lost spin shows its result first; wait for the lock screen itself
    [self waitFor:^BOOL{
        NSInteger mode = [[self watcher:@"reels"][@"mode"] integerValue];
        return mode == SGOverlayModeLocked || mode == SGOverlayModeFrozen;
    } timeout:30 label:@"lock screen" then:^(BOOL ok) { [self after:0.5 do:^{
        NSDictionary *w = [self watcher:@"reels"];
        SLLog(@"LOCKED %@", [self stateLine]);
        [self check:e.state == SGGameStateLocked what:@"ends locked"];
        BOOL frozen = e.lockReason == SGLockReasonFreeze;
        [self check:[w[@"mode"] isEqual:@(frozen ? SGOverlayModeFrozen : SGOverlayModeLocked)] what:@"lock screen matches lock reason"];
        [self check:![w[@"scrollEnabled"] boolValue] what:@"reels can't scroll when locked"];
        [self check:![self swipeReel] what:@"swipe refused when locked"];
        [self check:[[self media][@"mediaBlocked"] boolValue] what:@"video paused when locked"];
        BOOL anyPlaying = NO;
        for (NSNumber *rate in [self media][@"playerRates"]) if (rate.floatValue > 0) anyPlaying = YES;
        [self check:!anyPlaying what:@"no player running behind the lock"];
        [self check:[[self media][@"audible"] integerValue] == 0 what:@"sound muted behind the lock"];
        // Instagram trying to unmute while locked doesn't get through
        for (UICollectionViewCell *cell in [self frontReels].pager.visibleCells) {
            ((SLReelCell *)cell).player.muted = NO;
            ((SLReelCell *)cell).audio.muted = NO;
            AudioQueueSetParameter(((SLReelCell *)cell).queue, kAudioQueueParam_Volume, 1.0);
        }
        [self check:[[self media][@"audible"] integerValue] == 0 what:@"unmuting refused while locked"];
        [self snap:frozen ? @"frozen" : @"locked"];

        // Feed is locked too, story tray still reachable
        self.tabs.selectedIndex = 0;
        [self after:1.5 do:^{
            NSDictionary *f = [self watcher:@"feed"];
            [self check:[f[@"mode"] isEqual:@(SGOverlayModeFeedLocked)] what:@"feed locked too"];
            [self check:![f[@"scrollEnabled"] boolValue] what:@"feed can't scroll when locked"];
            CGRect frame = CGRectFromString(f[@"overlayFrame"]);
            UICollectionView *cv = [self feed].collectionView;
            CGFloat trayBottomOnScreen = cv.frame.origin.y + 104 + cv.adjustedContentInset.top;
            SLLog(@"feed overlay %@, tray bottom %.0f", f[@"overlayFrame"], trayBottomOnScreen);
            [self check:fabs(frame.origin.y - trayBottomOnScreen) < 30 what:@"feed lock starts right under the story tray"];
            [self snap:@"feed-locked"];

            // Tap the story tray: hit-test at the tray to be sure nothing covers it
            UIWindow *window = cv.window;
            CGPoint trayPoint = [cv convertPoint:CGPointMake(50, 52) toView:window];
            UIView *hit = [window hitTest:trayPoint withEvent:nil];
            SLTrayCell *tray = (SLTrayCell *)[cv cellForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]];
            [self check:[hit isDescendantOfView:tray] what:@"story tray is tappable under feed lock"];
            [[self feed] openStory];
            [self after:1.6 do:^{
                SLStoryViewController *story = (SLStoryViewController *)[self feed].presentedViewController;
                [self check:[story isKindOfClass:[SLStoryViewController class]] what:@"story opens"];
                [self check:story.player.rate > 0 what:@"story video plays while reels/feed are locked"];
                [self check:!story.player.muted what:@"story keeps its sound while reels/feed are locked"];
                [self check:story.queue && SGSoundActualVolume(story.queue) > 0 what:@"story's own player keeps its sound while locked"];
                [self check:![[self media][@"mediaBlocked"] boolValue] what:@"media not blocked over a story"];
                BOOL hiddenReelPlaying = NO;
                for (UICollectionViewCell *cell in ((IGSundialFeedViewController *)[self nav:1].viewControllers.firstObject).pager.visibleCells) {
                    if (((SLReelCell *)cell).player.rate > 0) hiddenReelPlaying = YES;
                }
                [self check:!hiddenReelPlaying what:@"locked reels don't start playing behind a story"];
                [self snap:@"story-while-locked"];
                [story close];
                [self after:1.2 do:^{
                    self.tabs.selectedIndex = 2;
                    [self after:1.0 do:^{
                        [self check:[self nav:2].topViewController != nil what:@"messages tab works while locked"];
                        [self snap:@"messages-while-locked"];
                        self.tabs.selectedIndex = 1;
                        [self after:1.2 do:^{
                            NSDictionary *w3 = [self watcher:@"reels"];
                            [self check:[w3[@"mode"] integerValue] == SGOverlayModeLocked || [w3[@"mode"] integerValue] == SGOverlayModeFrozen what:@"still locked after wandering around"];
                            [self finish];
                        }];
                    }];
                }];
            }];
        }];
    }]; }];
}

// 2. Leaving during the cold start resets the clock
- (void)scenario_leave {
    SGEngine *e = [SGEngine shared];
    self.tabs.selectedIndex = 1;
    NSTimeInterval scale = [SGEngine timeScale];
    [self after:e.coldStartDuration * scale * 0.5 do:^{
        double before = [e coldStartRemaining];
        SLLog(@"halfway: %.1f s left", before);
        self.tabs.selectedIndex = 0;
        [self after:2.0 do:^{
            self.tabs.selectedIndex = 1;
            [self after:0.6 do:^{
                double after = [e coldStartRemaining];
                SLLog(@"came back: %.1f s left (duration %.0f)", after, e.coldStartDuration);
                [self check:after > e.coldStartDuration * 0.9 what:@"leaving restarts the cold start clock"];
                [self check:!e.coldStartServed what:@"still not served"];
                [self snap:@"coldstart-restarted"];
                [self finish];
            }];
        }];
    }];
}

// 3. Reels sent in chats: five a day play no matter what, whatever Instagram chains after one
// is a normal reel, and past five a chat reel gets the same rules, with a way out
- (void)scenario_dm {
    SGEngine *e = [SGEngine shared];
    SLInboxViewController *inbox = (SLInboxViewController *)[self nav:2].viewControllers.firstObject;
    NSArray *names = @[@"alex", @"mara", @"teo", @"ines", @"luca"];
    NSMutableArray<NSArray *> *sent = [NSMutableArray array];
    for (NSInteger i = 0; i < 6; i++) [sent addObject:SLMediaList(nil, 0, nil)];
    self.tabs.selectedIndex = 2;

    __block void (^openNext)(NSInteger);
    __block void (^afterFive)(void);
    openNext = ^(NSInteger i) {
        if (i == 5) { afterFive(); return; }
        [inbox openReelFrom:[NSString stringWithFormat:@"%@ sent a reel", names[i]] media:sent[i]];
        [self after:1.2 do:^{
            NSDictionary *w = [self watcher:@"reels"];
            NSString *n = [NSString stringWithFormat:@" (chat reel %ld)", (long)i + 1];
            [self check:[w[@"kind"] isEqual:@"chat"] what:[@"recognised as sent in a chat" stringByAppendingString:n]];
            [self check:[w[@"mode"] isEqual:@(SGOverlayModeNone)] what:[@"no cold start" stringByAppendingString:n]];
            [self check:![[self media][@"mediaBlocked"] boolValue] && [[self media][@"audible"] integerValue] > 0 what:[@"plays with sound" stringByAppendingString:n]];
            [self check:e.unitsSeen == 0 && !e.coldStartServed what:[@"costs nothing" stringByAppendingString:n]];
            [self check:e.chatReelsLeftToday == 4 - i what:[@"allowance goes down" stringByAppendingString:n]];
            if (i > 0) { openNext(i + 1); return; }

            [self snap:@"dm-chat-reel"];
            // Swiping on from the reel you were sent: that's ordinary reels again
            [self swipeReel];
            [self after:1.2 do:^{
                NSDictionary *w2 = [self watcher:@"reels"];
                [self check:[w2[@"kind"] isEqual:@"other"] what:@"reel chained after a chat reel is a normal reel"];
                [self check:[w2[@"mode"] isEqual:@(SGOverlayModeColdStart)] what:@"chained reel gets the cold start"];
                [self check:[w2[@"hasExit"] boolValue] what:@"chained reel offers Not now"];
                [self snap:@"dm-chained-coldstart"];
                openNext(i + 1);
            }];
        }];
    };
    afterFive = ^{
        // Watching one of them again is free
        [inbox openReelFrom:@"alex sent a reel" media:sent[0]];
        [self after:1.2 do:^{
            [self check:[[self watcher:@"reels"][@"mode"] isEqual:@(SGOverlayModeNone)] what:@"re-opening a chat reel already seen is free"];
            [self check:e.chatReelsLeftToday == 0 what:@"re-opening doesn't use the allowance"];

            // A sixth one: normal rules, with Not now back to the chat
            [inbox openReelFrom:@"ana sent a reel" media:sent[5]];
            [self after:1.2 do:^{
                NSDictionary *w = [self watcher:@"reels"];
                [self check:[w[@"kind"] isEqual:@"other"] what:@"sixth chat reel is a normal reel"];
                [self check:[w[@"mode"] isEqual:@(SGOverlayModeColdStart)] what:@"sixth chat reel gets the cold start"];
                [self check:[w[@"hasExit"] boolValue] what:@"sixth chat reel offers Not now"];
                [self snap:@"dm-sixth-coldstart"];

                SGOverlayView *overlay = [self overlayIn:[self frontReels].view];
                UIButton *exit = nil;
                for (UIView *v in overlay.subviews) if ([v isKindOfClass:[UIButton class]] && !v.hidden) exit = (UIButton *)v;
                [self check:exit != nil what:@"Not now button visible"];
                [exit sendActionsForControlEvents:UIControlEventTouchUpInside];
                [self after:1.0 do:^{
                    [self check:[[self nav:2].topViewController isKindOfClass:NSClassFromString(@"IGDirectThreadViewController")] what:@"Not now goes back to the chat"];
                    [self check:![[self media][@"mediaBlocked"] boolValue] what:@"media unblocked after leaving"];
                    [self snap:@"dm-back-in-chat"];

                    // Sit the cold start out, then hop between new shared reels: each one costs
                    [inbox openReelFrom:@"mara sent another reel" media:nil];
                    [self waitFor:^BOOL{ return e.coldStartServed; } timeout:200 label:@"cold start" then:^(BOOL ok) {
                        [self after:0.8 do:^{
                            SLLog(@"DM reel open: %@", [self stateLine]);
                            [self check:e.unitsSeen == 1 what:@"opening a DM reel past the five counts as one reel"];
                            __block NSInteger opens = 0;
                            [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
                                if (e.state != SGGameStateFree || opens >= 25) {
                                    [t invalidate];
                                    SLLog(@"after %ld re-opens: %@", (long)opens, [self stateLine]);
                                    [self check:e.state != SGGameStateFree what:@"hopping between shared reels hits the wall too"];
                                    [self after:1.0 do:^{
                                        [self snap:@"dm-gate"];
                                        // Locked: the five you were sent still play
                                        [e lockForTesting:SGLockReasonRoulette];
                                        [inbox openReelFrom:@"mara sent a reel" media:sent[1]];
                                        [self after:1.2 do:^{
                                            NSDictionary *w3 = [self watcher:@"reels"];
                                            [self check:[w3[@"kind"] isEqual:@"chat"] && [w3[@"mode"] isEqual:@(SGOverlayModeNone)] what:@"chat reel plays while locked"];
                                            [self check:![[self media][@"mediaBlocked"] boolValue] what:@"chat reel not paused while locked"];
                                            [self snap:@"dm-chat-while-locked"];
                                            [self finish];
                                        }];
                                    }];
                                    return;
                                }
                                [inbox openReelFrom:@"teo sent a reel" media:nil];
                                opens += 1;
                            }];
                        }];
                    }];
                }];
            }];
        }];
    };
    [self after:1.0 do:^{ openNext(0); }];
}

// 4. Home feed: its own cold start with the story tray still in reach, then the same machine
// as Reels. Instagram jumping the feed back up makes scrolling down cost again.
- (void)scenario_feed {
    SGEngine *e = [SGEngine shared];
    self.tabs.selectedIndex = 0;
    [self after:1.0 do:^{
        NSDictionary *f = [self watcher:@"feed"];
        [self check:[f[@"mode"] isEqual:@(SGOverlayModeFeedColdStart)] what:@"feed has its own cold start"];
        [self check:![f[@"scrollEnabled"] boolValue] what:@"feed can't scroll during its cold start"];
        [self check:![self swipeFeed] what:@"feed swipe refused during its cold start"];
        [self check:[[self media][@"mediaBlocked"] boolValue] what:@"feed video paused during its cold start"];
        CGRect frame = CGRectFromString(f[@"overlayFrame"]);
        UICollectionView *cv = [self feed].collectionView;
        CGFloat trayBottomOnScreen = cv.frame.origin.y + 104 + cv.adjustedContentInset.top;
        [self check:fabs(frame.origin.y - trayBottomOnScreen) < 30 what:@"feed cold start starts right under the story tray"];
        UIView *hit = [cv.window hitTest:[cv convertPoint:CGPointMake(50, 52) toView:cv.window] withEvent:nil];
        [self check:[hit isDescendantOfView:[cv cellForItemAtIndexPath:[NSIndexPath indexPathForItem:0 inSection:0]]] what:@"story tray is tappable during the feed's cold start"];
        [self snap:@"feed-cold"];

        CFTimeInterval start = CACurrentMediaTime();
        NSTimeInterval expected = [e coldStartRemainingFor:SGColdFeed] * [SGEngine timeScale];
        [self waitFor:^BOOL{ return [e coldStartServedFor:SGColdFeed]; } timeout:200 label:@"feed cold start" then:^(BOOL ok) {
            NSTimeInterval took = CACurrentMediaTime() - start;
            SLLog(@"feed cold start finished %.1fs after the check (clock said %.1fs left)", took, expected);
            [self check:ok && took > expected - 0.5 && took < expected + 1.5 what:@"feed cold start lasts its full duration"];
            [self after:0.8 do:^{
                [self check:[[self watcher:@"feed"][@"mode"] isEqual:@(SGOverlayModeNone)] what:@"feed opens after its wait"];
                [self check:[[self watcher:@"feed"][@"scrollEnabled"] boolValue] what:@"feed scrolls after its wait"];
                [self check:e.unitsSeen == 0 what:@"first feed screen is free"];
                [self check:!e.coldStartServed what:@"the feed's wait doesn't open Reels"];
                [self snap:@"feed-free"];
                self.tabs.selectedIndex = 1;
                [self after:1.2 do:^{
                    [self check:[[self watcher:@"reels"][@"mode"] isEqual:@(SGOverlayModeColdStart)] what:@"Reels still have their own cold start"];
                    self.tabs.selectedIndex = 0;
                    [self after:1.2 do:^{ [self feedJumpThenGate]; }];
                }];
            }];
        }];
    }];
}

- (void)feedJumpThenGate {
    SGEngine *e = [SGEngine shared];
    [e setFreeRunForTesting:100];
    // Each swipe moves 0.9 of a screen, so three swipes reach the third screen: two new ones
    [self swipeFeed:3 then:^{
        NSInteger mark = e.unitsSeen;
        [self check:mark == 2 what:@"two new feed screens cost two"];
        // The Home icon tapped again: Instagram scrolls the feed back to the top
        UICollectionView *cv = [self feed].collectionView;
        [cv setContentOffset:CGPointMake(0, -cv.adjustedContentInset.top) animated:YES];
        [self after:1.5 do:^{
            [self check:e.unitsSeen == mark what:@"jumping back up costs nothing by itself"];
            [self swipeFeed:2 then:^{
                [self check:e.unitsSeen == mark + 1 what:@"after Instagram jumps the feed back up, scrolling down costs again"];
                SLLog(@"feed after jump: %@", [self stateLine]);
                [e setFreeRunForTesting:2];
                [self feedToGate];
            }];
        }];
    }];
}

- (void)feedToGate {
    SGEngine *e = [SGEngine shared];
    [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        if (e.state != SGGameStateFree) {
            [t invalidate];
            SLLog(@"feed gate after %ld screens: %@", (long)e.unitsSeen, [self stateLine]);
            [self after:0.8 do:^{
                NSDictionary *f = [self watcher:@"feed"];
                if (e.state == SGGameStateSpinPending) {
                    [self check:[f[@"mode"] isEqual:@(SGOverlayModeRoulette)] what:@"roulette on the feed"];
                    [self snap:@"feed-roulette"];
                    [self waitFor:^BOOL{ return ![[self watcher:@"feed"][@"mode"] isEqual:@(SGOverlayModeRoulette)]; } timeout:30 label:@"feed spin" then:^(BOOL ok) {
                        SLLog(@"after feed spin: %@", [self stateLine]);
                        [self after:1.0 do:^{
                            [self snap:@"feed-after-spin"];
                            [self finish];
                        }];
                    }];
                } else {
                    // A lost spin still shows its result first, then the lock
                    [self waitFor:^BOOL{ return [[self watcher:@"feed"][@"mode"] isEqual:@(SGOverlayModeFeedLocked)]; } timeout:30 label:@"feed lock" then:^(BOOL ok) {
                        [self check:ok what:@"feed lock covers the feed"];
                        [self check:![[self watcher:@"feed"][@"scrollEnabled"] boolValue] what:@"locked feed can't scroll"];
                        [self check:![self swipeFeed] what:@"feed swipe refused when locked"];
                        [self after:0.6 do:^{
                            [self snap:@"feed-locked"];
                            [self finish];
                        }];
                    }];
                }
            }];
            return;
        }
        [self swipeFeed];
    }];
}

// 5. Just show the cold start (for restart escalation checks)
- (void)scenario_cold {
    SGEngine *e = [SGEngine shared];
    self.tabs.selectedIndex = 1;
    [self after:1.5 do:^{
        NSInteger expected = [[NSUserDefaults standardUserDefaults] integerForKey:@"SGExpectCold"];
        SLLog(@"cold start duration %.0f (expected %ld)", e.coldStartDuration, (long)expected);
        if (expected) [self check:llround(e.coldStartDuration) == expected what:[NSString stringWithFormat:@"cold start is %lds", (long)expected]];
        [self snap:[NSString stringWithFormat:@"cold-%ld", (long)llround(e.coldStartDuration)]];
        [self finish];
    }];
}

// 7. Re-signing fixes: login keychain, app group folder, TestFlight nag
- (void)scenario_sideload {
    // Instagram saves its session into Meta's keychain group, which a re-signed app can't use
    NSString *group = @"MH9GU9K5PX.shared";
    NSDictionary *query = @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
                             (__bridge id)kSecAttrService: @"com.slopgram.test",
                             (__bridge id)kSecAttrAccount: @"session",
                             (__bridge id)kSecAttrAccessGroup: group };
    // Control: without the fix, Meta's group really is refused
    OSStatus (*rawAdd)(CFDictionaryRef, CFTypeRef *) = dlsym(RTLD_DEFAULT, "SecItemAdd");
    NSMutableDictionary *raw = [query mutableCopy];
    raw[(__bridge id)kSecValueData] = [@"x" dataUsingEncoding:NSUTF8StringEncoding];
    OSStatus refused = rawAdd((__bridge CFDictionaryRef)raw, NULL);
    SLLog(@"keychain add without the fix: %d", (int)refused);
    [self check:refused == errSecMissingEntitlement what:@"control: Meta's keychain group is refused without the fix"];

    int before = SGKeychainRewriteCount();
    SecItemDelete((__bridge CFDictionaryRef)query);
    NSMutableDictionary *add = [query mutableCopy];
    add[(__bridge id)kSecValueData] = [@"token-123" dataUsingEncoding:NSUTF8StringEncoding];
    OSStatus added = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    SLLog(@"keychain add status %d", (int)added);
    [self check:added == errSecSuccess what:@"login saved despite Meta's keychain group"];

    NSMutableDictionary *read = [query mutableCopy];
    read[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef result = NULL;
    OSStatus found = SecItemCopyMatching((__bridge CFDictionaryRef)read, &result);
    NSString *token = result ? [[NSString alloc] initWithData:(__bridge_transfer NSData *)result encoding:NSUTF8StringEncoding] : nil;
    [self check:found == errSecSuccess && [token isEqual:@"token-123"] what:@"login read back on next launch"];

    OSStatus updated = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)@{ (__bridge id)kSecValueData: [@"token-456" dataUsingEncoding:NSUTF8StringEncoding] });
    [self check:updated == errSecSuccess what:@"login updated"];
    [self check:SecItemDelete((__bridge CFDictionaryRef)query) == errSecSuccess what:@"login deleted on logout"];
    SLLog(@"keychain rewrites %d", SGKeychainRewriteCount() - before);
    [self check:SGKeychainRewriteCount() - before >= 5 what:@"every keychain call went through SlopGram's fix"];

    NSURL *container = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:@"group.com.burbn.instagram"];
    NSURL *probe = [container URLByAppendingPathComponent:@"probe.txt"];
    BOOL wrote = container && [@"ok" writeToURL:probe atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [self check:wrote what:@"shared app group folder is writable"];

    NSURL *receipt = [[NSBundle mainBundle] appStoreReceiptURL];
    SLLog(@"receipt %@", receipt.lastPathComponent);
    [self check:![receipt.lastPathComponent isEqual:@"sandboxReceipt"] what:@"app doesn't look like a TestFlight build"];

    UIViewController *top = self.tabs;
    [top presentViewController:[SLTestFlightUpdateNudgeViewController new] animated:NO completion:nil];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"TestFlight Update Available"
                                                                   message:@"Thank you for testing Instagram Beta. Please update the app using TestFlight to access new features and improvements."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [top presentViewController:alert animated:NO completion:nil];
    [self after:0.8 do:^{
        [self check:top.presentedViewController == nil what:@"TestFlight update nag never shows"];
        UIAlertController *normal = [UIAlertController alertControllerWithTitle:@"Delete post?" message:nil preferredStyle:UIAlertControllerStyleAlert];
        [top presentViewController:normal animated:NO completion:nil];
        [self after:0.8 do:^{
            [self check:top.presentedViewController == normal what:@"other pop-ups still show"];
            [self snap:@"sideload"];
            [top dismissViewControllerAnimated:NO completion:^{ [self finish]; }];
        }];
    }];
}

// 6. Fresh reels cost: tapping the Reels icon again, pull to refresh, or Instagram swapping the
// pile some other way. Going back up yourself to rewatch stays free.
- (void)scenario_refresh {
    SGEngine *e = [SGEngine shared];
    __block NSInteger mark = 0;
    self.tabs.selectedIndex = 1;
    [self steps:@[
        ^(void (^next)(void)) {
            [self after:1.0 do:^{
                [[self frontReels] triggerRefreshFromTabTap];
                [self after:0.8 do:^{
                    [self check:e.unitsSeen == 0 && [[self watcher:@"reels"][@"mode"] isEqual:@(SGOverlayModeColdStart)]
                           what:@"the Reels icon during the cold start neither costs nor skips it"];
                    next();
                }];
            }];
        },
        ^(void (^next)(void)) {
            [self waitFor:^BOOL{ return e.coldStartServed; } timeout:200 label:@"cold start" then:^(BOOL ok) {
                [self after:1.0 do:^{
                    [e setFreeRunForTesting:100];
                    [self swipeReels:4 then:next];
                }];
            }];
        },
        ^(void (^next)(void)) {
            mark = e.unitsSeen;
            [self check:mark == 5 what:@"five reels watched"];
            [[self frontReels] triggerRefreshFromTabTap];
            [self after:1.5 do:^{
                SLLog(@"icon tap: seen %ld -> %ld", (long)mark, (long)e.unitsSeen);
                [self check:[[self watcher:@"reels"][@"index"] integerValue] == 0 what:@"the Reels icon goes back to the top"];
                [self check:e.unitsSeen == mark + 1 what:@"tapping the Reels icon again costs a reel"];
                [self snap:@"refresh-icon"];
                [self swipeReels:3 then:next];
            }];
        },
        ^(void (^next)(void)) {
            SLLog(@"after icon tap and 3 swipes: %@", [self stateLine]);
            [self check:e.unitsSeen == mark + 4 what:@"every fresh reel after the icon tap costs, even where you'd been"];
            mark = e.unitsSeen;
            [self dragReelsBackTo:0 then:^{
                [self swipeReels:2 then:^{
                    [self check:e.unitsSeen == mark what:@"scrolling back up yourself to rewatch is free"];
                    next();
                }];
            }];
        },
        ^(void (^next)(void)) {
            // Back at the top, Instagram swaps the reels in place (a pull to refresh nobody announced)
            [self dragReelsBackTo:0 then:^{
                [[self frontReels] slNewPileJumping:NO];
                [self after:1.5 do:^{
                    [self check:e.unitsSeen == mark + 1 what:@"reels swapped in place cost a reel"];
                    [self swipeReels:2 then:^{
                        [self check:e.unitsSeen == mark + 3 what:@"and every new one after costs too"];
                        mark = e.unitsSeen;
                        next();
                    }];
                }];
            }];
        },
        ^(void (^next)(void)) {
            // Instagram jumping to the top with new reels on its own
            [[self frontReels] slNewPileJumping:YES];
            [self after:1.5 do:^{
                [self check:e.unitsSeen == mark + 1 what:@"an unannounced jump to fresh reels costs a reel"];
                [self swipeReels:2 then:^{
                    [self check:e.unitsSeen == mark + 3 what:@"and so do the reels after it"];
                    mark = e.unitsSeen;
                    next();
                }];
            }];
        },
        ^(void (^next)(void)) {
            [[self frontReels] _refreshReelsWithParamsForNetworkRequest:0 userDidPullToRefresh:YES];
            [self after:1.5 do:^{
                [self check:e.unitsSeen == mark + 1 what:@"pull to refresh costs a reel, once"];
                [self swipeReels:1 then:^{
                    [self check:e.unitsSeen == mark + 2 what:@"and the next reel costs too"];
                    [self snap:@"refresh-pull"];
                    [self finish];
                }];
            }];
        },
    ]];
}

// 11. Sound: videos stay silent until Reels or the feed is unlocked; stories keep theirs
- (void)scenario_sound {
    SGEngine *e = [SGEngine shared];
    SLProfileViewController *profile = (SLProfileViewController *)[self nav:3].viewControllers.firstObject;
    __block SLStoryViewController *story = nil;
    [self steps:@[
        ^(void (^next)(void)) {
            self.tabs.selectedIndex = 3;
            [self after:1.2 do:^{
                [self check:profile.player.rate > 0 what:@"a video post on a profile plays"];
                [self check:profile.player.muted what:@"but silently before anything is unlocked"];
                profile.player.muted = NO;
                [self check:profile.player.muted what:@"Instagram can't unmute it either"];
                [self snap:@"sound-profile-cold"];
                next();
            }];
        },
        ^(void (^next)(void)) {
            self.tabs.selectedIndex = 0;
            [self after:1.0 do:^{
                [[self feed] openStory];
                [self after:1.6 do:^{
                    story = (SLStoryViewController *)[self feed].presentedViewController;
                    SLLog(@"story %@ rate=%.1f muted=%d media=%@", story, story.player.rate, story.player.muted, [self media]);
                    [self check:[story isKindOfClass:[SLStoryViewController class]] && story.player.rate > 0 && !story.player.muted
                           what:@"a story keeps its sound before anything is unlocked"];
                    [story close];
                    [self after:1.2 do:next];
                }];
            }];
        },
        ^(void (^next)(void)) {
            // Your own story laid over the still-cold feed inside the app's own container
            SLStoryViewController *overFeed = [[self feed] openStoryInline];
            [self after:1.2 do:^{
                SLLog(@"inline story rate=%.1f muted=%d queue=%.2f media=%@", overFeed.player.rate, overFeed.player.muted,
                      overFeed.queue ? SGSoundActualVolume(overFeed.queue) : -1, [self media]);
                [self check:overFeed.player.rate > 0 && !overFeed.player.muted what:@"a story laid over the cold feed plays with sound"];
                [self check:overFeed.queue && SGSoundActualVolume(overFeed.queue) > 0 what:@"and its own player keeps its sound"];
                [self check:![[self media][@"mediaBlocked"] boolValue] what:@"nothing paused under that story"];
                [self snap:@"sound-story-over-feed"];
                [overFeed close];
                [self after:1.2 do:next];
            }];
        },
        ^(void (^next)(void)) {
            [self waitFor:^BOOL{ return [e coldStartServedFor:SGColdFeed]; } timeout:200 label:@"feed cold start" then:^(BOOL ok) {
                self.tabs.selectedIndex = 3;
                [self after:1.2 do:^{
                    [self check:profile.player.rate > 0 && !profile.player.muted what:@"sound comes back once the feed is unlocked"];
                    [self check:![[self media][@"soundBlocked"] boolValue] what:@"nothing held off once unlocked"];
                    [e lockForTesting:SGLockReasonRoulette];
                    [self after:0.8 do:^{
                        [self check:profile.player.muted what:@"silent again once locked"];
                        [self snap:@"sound-profile-locked"];
                        next();
                    }];
                }];
            }];
        },
        ^(void (^next)(void)) {
            self.tabs.selectedIndex = 0;
            [self after:1.0 do:^{
                [[self feed] openStory];
                [self after:1.6 do:^{
                    story = (SLStoryViewController *)[self feed].presentedViewController;
                    [self check:story.player.rate > 0 && !story.player.muted what:@"a story keeps its sound while locked"];
                    [story close];
                    [self after:1.2 do:^{
                        self.tabs.selectedIndex = 2;
                        [self after:1.0 do:^{
                            [self check:![[self media][@"soundBlocked"] boolValue] what:@"messages aren't silenced while locked"];
                            [self finish];
                        }];
                    }];
                }];
            }];
        },
    ]];
}

// 8. Your own reels: never limited, even locked; trial reels too. Someone else's reel
// chained after yours is still locked.
- (void)scenario_own {
    SGEngine *e = [SGEngine shared];
    self.tabs.selectedIndex = 3;
    SLProfileViewController *profile = (SLProfileViewController *)[self nav:3].viewControllers.firstObject;
    [self after:0.8 do:^{
        [profile openOwnReels];
        [self after:1.2 do:^{
            NSDictionary *w = [self watcher:@"reels"];
            [self check:[w[@"kind"] isEqual:@"own"] what:@"own reel recognised"];
            [self check:[w[@"mode"] isEqual:@(SGOverlayModeNone)] what:@"no cold start on your own reels"];
            [self check:[w[@"scrollEnabled"] boolValue] what:@"own reels scroll"];
            [self check:![[self media][@"mediaBlocked"] boolValue] && [[self media][@"audible"] integerValue] > 0 what:@"own reel plays with sound"];
            [self snap:@"own-free"];
            __block NSInteger swipes = 0;
            [NSTimer scheduledTimerWithTimeInterval:0.8 repeats:YES block:^(NSTimer *t) {
                if (swipes++ < 4) { [self swipeReel]; return; }
                [t invalidate];
                SLLog(@"after 4 own reels: %@", [self stateLine]);
                [self check:e.unitsSeen == 0 && e.state == SGGameStateFree what:@"own reels cost nothing"];
                [self check:!e.coldStartServed what:@"own reels don't use up the cold start"];

                [e lockForTesting:SGLockReasonFreeze];
                [self after:0.8 do:^{
                    NSDictionary *w2 = [self watcher:@"reels"];
                    [self check:[w2[@"mode"] isEqual:@(SGOverlayModeNone)] what:@"own reels never freeze, even locked"];
                    [self check:[w2[@"scrollEnabled"] boolValue] what:@"own reels scroll while locked"];
                    [self check:![[self media][@"mediaBlocked"] boolValue] what:@"own reel plays while locked"];
                    [self snap:@"own-while-locked"];

                    // Reel 6 is your last; Instagram chains a stranger's reel after it
                    [self swipeReel];
                    [self after:0.8 do:^{
                        [self swipeReel];
                        [self after:1.0 do:^{
                            NSDictionary *w3 = [self watcher:@"reels"];
                            SLLog(@"chained reel: %@", w3);
                            [self check:[w3[@"kind"] isEqual:@"other"] what:@"stranger's reel after yours recognised"];
                            // Covered by the cold start first (never served yet), the lock after
                            [self check:[w3[@"mode"] integerValue] != SGOverlayModeNone && ![w3[@"scrollEnabled"] boolValue] what:@"stranger's reel is still covered"];
                            [self check:[[self media][@"mediaBlocked"] boolValue] what:@"stranger's reel paused"];
                            [self snap:@"own-then-stranger"];

                            [[self nav:3] popToRootViewControllerAnimated:NO];
                            [profile openTrialReels];
                            [self after:1.5 do:^{
                                NSDictionary *w4 = [self watcher:@"reels"];
                                [self check:[w4[@"kind"] isEqual:@"own"] what:@"trial reel recognised from the trial list"];
                                [self check:[w4[@"mode"] isEqual:@(SGOverlayModeNone)] what:@"trial reels open while locked"];
                                [self check:[self swipeReel] what:@"trial reels scroll while locked"];
                                [self after:0.8 do:^{
                                    [self check:[[self watcher:@"reels"][@"mode"] isEqual:@(SGOverlayModeNone)] what:@"next trial reel open too"];
                                    [self snap:@"trial-while-locked"];
                                    [self finish];
                                }];
                            }];
                        }];
                    }];
                }];
            }];
        }];
    }];
}

// 10. Long press on Explore's grid: no preview of any kind
- (void)scenario_peek {
    IGFeedPreviewHandler *handler = [IGFeedPreviewHandler new];
    [self check:[handler previewingContext:nil viewControllerForLocation:CGPointZero] == nil what:@"no peek preview"];
    [self check:[handler contextMenuInteraction:nil configurationForMenuAtLocation:CGPointZero] == nil what:@"no context menu preview"];
    [self check:[handler contextMenuConfigurationForCollectionViewCell:nil collectionView:nil viewController:nil location:CGPointZero] == nil what:@"no grid cell preview"];
    [self finish];
}

// 9. Saved reels: no cold start, cost nothing, but a lock still covers them
- (void)scenario_saved {
    SGEngine *e = [SGEngine shared];
    self.tabs.selectedIndex = 3;
    SLProfileViewController *profile = (SLProfileViewController *)[self nav:3].viewControllers.firstObject;
    [self after:0.8 do:^{
        [profile openSaved:YES];
        [self after:1.2 do:^{
            NSDictionary *w = [self watcher:@"reels"];
            [self check:[w[@"kind"] isEqual:@"saved"] what:@"saved reel recognised"];
            [self check:[w[@"mode"] isEqual:@(SGOverlayModeNone)] what:@"no cold start on saved reels"];
            [self check:![[self media][@"mediaBlocked"] boolValue] what:@"saved reel plays"];
            [self snap:@"saved-free"];
            __block NSInteger swipes = 0;
            [NSTimer scheduledTimerWithTimeInterval:0.8 repeats:YES block:^(NSTimer *t) {
                if (swipes++ < 4) { [self swipeReel]; return; }
                [t invalidate];
                SLLog(@"after 4 saved reels: %@", [self stateLine]);
                [self check:e.unitsSeen == 0 && e.state == SGGameStateFree what:@"saved reels cost nothing"];

                // Instagram doesn't always say a reel is saved: the saved collection is enough
                [[self nav:3] popToRootViewControllerAnimated:NO];
                [profile openSaved:NO];
                [self after:1.2 do:^{
                    [self check:[[self watcher:@"reels"][@"kind"] isEqual:@"saved"] what:@"saved collection recognised without the saved flag"];
                    [self check:[[self watcher:@"reels"][@"mode"] isEqual:@(SGOverlayModeNone)] what:@"no cold start there either"];

                    [e lockForTesting:SGLockReasonRoulette];
                    [self after:0.8 do:^{
                        NSDictionary *w2 = [self watcher:@"reels"];
                        [self check:[w2[@"mode"] isEqual:@(SGOverlayModeLocked)] what:@"saved reels still respect a lock"];
                        [self check:![w2[@"scrollEnabled"] boolValue] what:@"locked saved reels can't scroll"];
                        [self check:[[self media][@"mediaBlocked"] boolValue] what:@"locked saved reel paused"];
                        [self snap:@"saved-locked"];
                        [self finish];
                    }];
                }];
            }];
        }];
    }];
}

@end

// MARK: App

@interface SLSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) SLDriver *driver;
@end

@implementation SLSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    UIWindow *window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    window.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    UITabBarController *tabs = [UITabBarController new];
    UINavigationController *home = [[UINavigationController alloc] initWithRootViewController:[SLFeedViewController new]];
    home.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Home" image:[UIImage systemImageNamed:@"house"] tag:0];
    UINavigationController *reels = [[UINavigationController alloc] initWithRootViewController:[IGSundialFeedViewController new]];
    reels.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Reels" image:[UIImage systemImageNamed:@"play.rectangle"] tag:1];
    UINavigationController *dms = [[UINavigationController alloc] initWithRootViewController:[SLInboxViewController new]];
    dms.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Messages" image:[UIImage systemImageNamed:@"paperplane"] tag:2];
    UINavigationController *profile = [[UINavigationController alloc] initWithRootViewController:[SLProfileViewController new]];
    profile.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Profile" image:[UIImage systemImageNamed:@"person.crop.circle"] tag:3];
    tabs.viewControllers = @[home, reels, dms, profile];

    window.rootViewController = tabs;
    [window makeKeyAndVisible];
    self.window = window;

    NSString *scenario = [[NSUserDefaults standardUserDefaults] stringForKey:@"SGAutotest"];
    if (scenario.length) {
        self.driver = [SLDriver new];
        self.driver.tabs = tabs;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.driver run:scenario];
        });
    }
}
@end

@interface SLAppDelegate : UIResponder <UIApplicationDelegate>
@end

@implementation SLAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    SLStart = CACurrentMediaTime();
    [[NSFileManager defaultManager] removeItemAtPath:SLLogPath() error:nil];
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"SGResetColdStarts"]) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"slopgram.coldStarts"];
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"slopgram.chatReels"];
    }
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryAmbient error:nil];
    return YES;
}
- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:session.role];
    config.delegateClass = [SLSceneDelegate class];
    return config;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([SLAppDelegate class]));
    }
}
