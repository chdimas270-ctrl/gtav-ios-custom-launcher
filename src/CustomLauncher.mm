// CustomLauncher.mm
// Standalone Landscape iOS Roleplay Launcher + FiveM-Style WKWebView NUI Overlay
// Built on the native ARM64 GTA V iOS engine (RAGE + DXMT/WineMetal + libgtacompat.dylib + ScriptHookV.dylib)
// Connects directly to your own NEOCITY RP backend API & UDP 7788 Multiplayer Relay.

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#import <objc/message.h>

static IMP gOrigInitWithPlayHost = NULL;
static IMP gOrigViewDidAppear = NULL;
static const void *kGTAPlayBlockKey = &kGTAPlayBlockKey;
static const void *kGTAHostVCKey = &kGTAHostVCKey;
static const void *kGTACustomShownKey = &kGTACustomShownKey;

typedef void (^GTAPlayBlock)(void);

typedef NS_ENUM(NSInteger, GTALaunchTab) {
    GTALaunchTabStory = 0,
    GTALaunchTabOnline = 1,
    GTALaunchTabRoleplay = 2
};

#pragma mark - Game File Scanner

@interface GTAGameScanResult : NSObject
@property (nonatomic, assign) BOOL hasCommonRpf;
@property (nonatomic, assign) BOOL hasUpdateRpf;
@property (nonatomic, assign) BOOL hasUpdate2Rpf;
@property (nonatomic, assign) NSInteger x64ArchiveCount;
@property (nonatomic, assign) NSInteger scriptModCount;
@property (nonatomic, assign) NSInteger dlcModCount;
@property (nonatomic, assign) unsigned long long totalBytes;
@property (nonatomic, assign) BOOL hasUnsafeMultisample;
@end

@implementation GTAGameScanResult
@end

static NSString *GTADocumentsDir(void) {
    NSArray<NSString *> *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    return paths.firstObject ?: NSHomeDirectory();
}

static NSString *GTAGameDir(void) {
    return [GTADocumentsDir() stringByAppendingPathComponent:@"GTAV"];
}

static NSString *GTACommandlinePath(void) {
    return [GTAGameDir() stringByAppendingPathComponent:@"commandline.txt"];
}

static NSString *GTAFormatBytes(unsigned long long bytes) {
    double gb = (double)bytes / (1024.0 * 1024.0 * 1024.0);
    if (gb >= 1.0) return [NSString stringWithFormat:@"%.1f GB", gb];
    double mb = (double)bytes / (1024.0 * 1024.0);
    return [NSString stringWithFormat:@"%.0f MB", mb];
}

static GTAGameScanResult *GTAScanGameDirectory(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *gameDir = GTAGameDir();
    [fm createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];

    GTAGameScanResult *res = [[GTAGameScanResult alloc] init];
    res.hasCommonRpf = [fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"common.rpf"]];
    res.hasUpdateRpf = [fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"update/update.rpf"]];
    res.hasUpdate2Rpf = [fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"update/update2.rpf"]];

    NSInteger x64Count = 0;
    for (char c = 'a'; c <= 'w'; c++) {
        NSString *name = [NSString stringWithFormat:@"x64%c.rpf", c];
        if ([fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:name]]) x64Count++;
    }
    res.x64ArchiveCount = x64Count;

    NSArray<NSString *> *scripts = [fm contentsOfDirectoryAtPath:[gameDir stringByAppendingPathComponent:@"scripts"] error:nil];
    NSInteger sCount = 0;
    for (NSString *item in scripts) {
        NSString *ext = item.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"dll"] || [ext isEqualToString:@"asi"]) sCount++;
    }
    res.scriptModCount = sCount;
    res.dlcModCount = (NSInteger)[fm contentsOfDirectoryAtPath:[gameDir stringByAppendingPathComponent:@"mods"] error:nil].count;

    NSString *cmdline = [NSString stringWithContentsOfFile:GTACommandlinePath() encoding:NSUTF8StringEncoding error:nil];
    if (cmdline && [cmdline rangeOfString:@"-multiSample" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        res.hasUnsafeMultisample = YES;
    }

    unsigned long long total = 0;
    NSDirectoryEnumerator<NSURL *> *en = [fm enumeratorAtURL:[NSURL fileURLWithPath:gameDir]
                                  includingPropertiesForKeys:@[NSURLFileSizeKey, NSURLIsRegularFileKey]
                                                     options:NSDirectoryEnumerationSkipsHiddenFiles
                                                errorHandler:nil];
    for (NSURL *u in en) {
        NSNumber *isFile = nil;
        [u getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
        if (isFile.boolValue) {
            NSNumber *sz = nil;
            [u getResourceValue:&sz forKey:NSURLFileSizeKey error:nil];
            total += sz.unsignedLongLongValue;
        }
    }
    res.totalBytes = total;
    return res;
}

#pragma mark - FiveM-Style WKWebView NUI Overlay

@interface GTAPassthroughOverlayView : UIView
@property (nonatomic, assign) BOOL nuiFocused;
@property (nonatomic, weak) UIButton *toggleButton;
@property (nonatomic, weak) WKWebView *webView;
@end

@implementation GTAPassthroughOverlayView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.toggleButton && !self.toggleButton.hidden) {
        CGPoint btnPoint = [self convertPoint:point toView:self.toggleButton];
        if ([self.toggleButton pointInside:btnPoint withEvent:event]) {
            return self.toggleButton;
        }
    }
    if (self.nuiFocused && self.webView && !self.webView.hidden) {
        return [super hitTest:point withEvent:event];
    }
    return nil;
}

@end

@interface GTARoleplayOverlayManager : NSObject <WKScriptMessageHandler, WKNavigationDelegate>
@property (nonatomic, strong) GTAPassthroughOverlayView *overlayView;
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) UIButton *toggleButton;
@property (nonatomic, copy) NSDictionary *sessionConfig;
+ (instancetype)shared;
- (void)attachToWindow:(UIWindow *)window config:(NSDictionary *)config;
- (void)sendNUIMessage:(NSDictionary *)payload;
- (void)detach;
@end

@implementation GTARoleplayOverlayManager

+ (instancetype)shared {
    static GTARoleplayOverlayManager *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[GTARoleplayOverlayManager alloc] init];
    });
    return inst;
}

- (void)attachToWindow:(UIWindow *)window config:(NSDictionary *)config {
    [self detach];
    if (!window) return;
    self.sessionConfig = [config copy];

    GTAPassthroughOverlayView *container = [[GTAPassthroughOverlayView alloc] initWithFrame:window.bounds];
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    container.backgroundColor = [UIColor clearColor];
    container.nuiFocused = YES;

    WKWebViewConfiguration *wkCfg = [[WKWebViewConfiguration alloc] init];
    wkCfg.allowsInlineMediaPlayback = YES;
    wkCfg.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    [wkCfg.userContentController addScriptMessageHandler:self name:@"rpNui"];

    WKWebView *wv = [[WKWebView alloc] initWithFrame:container.bounds configuration:wkCfg];
    wv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    wv.opaque = NO;
    wv.backgroundColor = [UIColor clearColor];
    wv.scrollView.backgroundColor = [UIColor clearColor];
    wv.scrollView.bounces = NO;
    wv.scrollView.scrollEnabled = NO;
    wv.navigationDelegate = self;
    [container addSubview:wv];

    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:@"MENU RP" forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightBold];
    btn.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.12 alpha:0.84];
    btn.layer.cornerRadius = 8.0;
    btn.layer.borderWidth = 1.0;
    btn.layer.borderColor = [UIColor colorWithRed:0.92 green:0.22 blue:0.26 alpha:0.8].CGColor;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn addTarget:self action:@selector(toggleNuiMenuTapped) forControlEvents:UIControlEventTouchUpInside];
    [container addSubview:btn];

    UILayoutGuide *safe = container.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [btn.topAnchor constraintEqualToAnchor:safe.topAnchor constant:8.0],
        [btn.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [btn.widthAnchor constraintEqualToConstant:86.0],
        [btn.heightAnchor constraintEqualToConstant:28.0]
    ]];

    container.webView = wv;
    container.toggleButton = btn;
    self.overlayView = container;
    self.webView = wv;
    self.toggleButton = btn;
    [window addSubview:container];

    NSString *customUrlStr = config[@"nuiUrl"];
    if (customUrlStr.length > 0 && ([customUrlStr hasPrefix:@"http://"] || [customUrlStr hasPrefix:@"https://"])) {
        NSURL *remoteURL = [NSURL URLWithString:customUrlStr];
        if (remoteURL) {
            [wv loadRequest:[NSURLRequest requestWithURL:remoteURL]];
            return;
        }
    }

    NSString *nuiDir = [[NSBundle mainBundle].bundlePath stringByAppendingPathComponent:@"custom-nui"];
    NSString *indexPath = [nuiDir stringByAppendingPathComponent:@"index.html"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:indexPath]) {
        [wv loadFileURL:[NSURL fileURLWithPath:indexPath]
allowingReadAccessToURL:[NSURL fileURLWithPath:nuiDir]];
    } else {
        container.nuiFocused = NO;
    }
}

- (void)toggleNuiMenuTapped {
    BOOL nextFocus = !self.overlayView.nuiFocused;
    self.overlayView.nuiFocused = nextFocus;
    [self sendNUIMessage:@{ @"type": @"toggleMenu", @"open": @(nextFocus) }];
}

- (void)sendNUIMessage:(NSDictionary *)payload {
    if (!self.webView || !payload) return;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!jsonData) return;
    NSString *jsonStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    NSString *js = [NSString stringWithFormat:@"window.postMessage(%@, '*');", jsonStr];
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.webView evaluateJavaScript:js completionHandler:nil];
    });
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [self sendNUIMessage:@{ @"type": @"initSession", @"config": self.sessionConfig ?: @{} }];
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.name isEqualToString:@"rpNui"] || ![message.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *body = (NSDictionary *)message.body;
    NSString *action = body[@"action"];
    if ([action isEqualToString:@"setFocus"]) {
        self.overlayView.nuiFocused = [body[@"focused"] boolValue];
    } else if ([action isEqualToString:@"dismissLoading"]) {
        self.overlayView.nuiFocused = NO;
    } else if ([action isEqualToString:@"getConfig"]) {
        [self sendNUIMessage:@{ @"type": @"initSession", @"config": self.sessionConfig ?: @{} }];
    } else if ([action isEqualToString:@"disconnect"]) {
        [self detach];
    }
}

- (void)detach {
    if (self.webView) {
        [self.webView.configuration.userContentController removeScriptMessageHandlerForName:@"rpNui"];
        [self.webView removeFromSuperview];
        self.webView = nil;
    }
    if (self.overlayView) {
        [self.overlayView removeFromSuperview];
        self.overlayView = nil;
    }
    self.toggleButton = nil;
}

@end

#pragma mark - Standalone Landscape NEOCITY RP Launcher

typedef NS_ENUM(NSInteger, GTAPickerMode) {
    GTAPickerModeGameFolder = 0,
    GTAPickerModeModOrScript = 1
};

@interface GTACustomLauncherViewController : UIViewController <UIDocumentPickerDelegate>
@property (nonatomic, copy) GTAPlayBlock onPlay;
@property (nonatomic, weak) UIViewController *hostVC;
@property (nonatomic, strong) GTAGameScanResult *lastScan;
@property (nonatomic, assign) GTALaunchTab activeTab;
@property (nonatomic, assign) GTAPickerMode pickerMode;

// Live RP backend state
@property (nonatomic, copy) NSString *accountDisplayName;
@property (nonatomic, copy) NSString *accountRoleStatus;
@property (nonatomic, copy) NSString *characterName;
@property (nonatomic, copy) NSString *characterJob;
@property (nonatomic, assign) NSInteger cashBalance;
@property (nonatomic, assign) NSInteger bankBalance;
@property (nonatomic, assign) NSInteger onlinePlayers;
@property (nonatomic, assign) BOOL serverOnline;

// Main Landscape UI
@property (nonatomic, strong) CAGradientLayer *heroGradient;
@property (nonatomic, strong) UIView *sidebarView;
@property (nonatomic, strong) UIView *tabIndicator;
@property (nonatomic, strong) UIButton *tabStoryBtn;
@property (nonatomic, strong) UIButton *tabOnlineBtn;
@property (nonatomic, strong) UIButton *tabRpBtn;
@property (nonatomic, strong) UIButton *accountPillBtn;

@property (nonatomic, strong) UILabel *heroEmblemLabel;
@property (nonatomic, strong) UILabel *heroTitleLabel;
@property (nonatomic, strong) UIButton *mainPlayButton;
@property (nonatomic, strong) UILabel *badgePillLabel;
@property (nonatomic, strong) UILabel *statusSubtitleLabel;
@property (nonatomic, strong) UILabel *footerBrandLabel;
@property (nonatomic, strong) NSLayoutConstraint *indicatorTopConstraint;
@end

@implementation GTACustomLauncherViewController

- (instancetype)initWithPlay:(GTAPlayBlock)onPlay host:(UIViewController *)host {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _onPlay = [onPlay copy];
        _hostVC = host;
        _activeTab = GTALaunchTabRoleplay;
        _accountDisplayName = @"Belum Login";
        _accountRoleStatus = @"Mode Tamu";
        _characterName = @"Warga Baru";
        _characterJob = @"Warga";
        _cashBalance = 5000;
        _bankBalance = 0;
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    [self ensureDefaults];
    [self buildLandscapeUI];
    [self selectTab:GTALaunchTabRoleplay];
    [self refreshGameFiles];
    [self pollRoleplayServer];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    self.heroGradient.frame = self.view.bounds;
}

- (void)ensureDefaults {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (![ud stringForKey:@"nc_server_name"]) [ud setObject:@"NEOCITY RP" forKey:@"nc_server_name"];
    if (![ud stringForKey:@"nc_api_url"]) [ud setObject:@"http://10.88.0.1:3001" forKey:@"nc_api_url"];
    if (![ud stringForKey:@"nc_relay_addr"]) [ud setObject:@"10.88.0.1:7788" forKey:@"nc_relay_addr"];
    if (![ud stringForKey:@"nc_relay_pass"]) [ud setObject:@"neocity-dev-pass" forKey:@"nc_relay_pass"];
    if (![ud stringForKey:@"nc_char_name"]) [ud setObject:@"Warga Baru" forKey:@"nc_char_name"];
    if ([ud objectForKey:@"fps"] == nil) [ud setInteger:60 forKey:@"fps"];
    if ([ud objectForKey:@"metalfx"] == nil) [ud setBool:YES forKey:@"metalfx"];
    if ([ud objectForKey:@"scripthook"] == nil) [ud setBool:YES forKey:@"scripthook"];
    [ud synchronize];
    self.characterName = [ud stringForKey:@"nc_char_name"] ?: @"Warga Baru";
}

#pragma mark - Build Landscape Rockstar/FiveM-Style Launcher UI

- (UIButton *)makeRailButton:(NSString *)title subtitle:(NSString *)sub action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    btn.layer.cornerRadius = 10.0;
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightHeavy];
    btn.titleLabel.numberOfLines = 2;
    btn.titleLabel.textAlignment = NSTextAlignmentCenter;
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [NSLayoutConstraint activateConstraints:@[
        [btn.widthAnchor constraintEqualToConstant:48.0],
        [btn.heightAnchor constraintEqualToConstant:44.0]
    ]];
    return btn;
}

- (void)buildLandscapeUI {
    // Full-bleed gradient background
    self.heroGradient = [CAGradientLayer layer];
    self.heroGradient.startPoint = CGPointMake(0.0, 0.0);
    self.heroGradient.endPoint = CGPointMake(1.0, 1.0);
    [self.view.layer insertSublayer:self.heroGradient atIndex:0];

    // Left vertical sidebar (like Rockstar / 5IVEIND launcher)
    self.sidebarView = [[UIView alloc] init];
    self.sidebarView.backgroundColor = [UIColor colorWithRed:0.04 green:0.04 blue:0.06 alpha:0.95];
    self.sidebarView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.sidebarView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.sidebarView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.sidebarView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.sidebarView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.sidebarView.widthAnchor constraintEqualToConstant:78.0]
    ]];

    // Top-left gold brand emblem
    UILabel *railLogo = [[UILabel alloc] init];
    railLogo.text = @"NC";
    railLogo.textAlignment = NSTextAlignmentCenter;
    railLogo.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightBlack];
    railLogo.textColor = [UIColor blackColor];
    railLogo.backgroundColor = [UIColor colorWithRed:0.98 green:0.72 blue:0.12 alpha:1.0];
    railLogo.layer.cornerRadius = 8.0;
    railLogo.clipsToBounds = YES;
    railLogo.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sidebarView addSubview:railLogo];

    self.tabStoryBtn = [self makeRailButton:@"GTA\nV" subtitle:nil action:@selector(tapStory)];
    self.tabOnlineBtn = [self makeRailButton:@"GTA\nONL" subtitle:nil action:@selector(tapOnline)];
    self.tabRpBtn = [self makeRailButton:@"NC\nRP" subtitle:nil action:@selector(tapRoleplay)];

    // Bottom utility icons (Files, Settings, Server)
    UIButton *filesBtn = [self makeRailButton:@"FILE" subtitle:nil action:@selector(openFilesModal)];
    UIButton *srvBtn = [self makeRailButton:@"SRV" subtitle:nil action:@selector(openServerModal)];
    UIButton *cfgBtn = [self makeRailButton:@"SET" subtitle:nil action:@selector(openSettingsModal)];

    [self.sidebarView addSubview:self.tabStoryBtn];
    [self.sidebarView addSubview:self.tabOnlineBtn];
    [self.sidebarView addSubview:self.tabRpBtn];
    [self.sidebarView addSubview:filesBtn];
    [self.sidebarView addSubview:srvBtn];
    [self.sidebarView addSubview:cfgBtn];

    // Active indicator bar on left edge of sidebar
    self.tabIndicator = [[UIView alloc] init];
    self.tabIndicator.backgroundColor = [UIColor colorWithRed:0.98 green:0.72 blue:0.12 alpha:1.0];
    self.tabIndicator.layer.cornerRadius = 2.0;
    self.tabIndicator.translatesAutoresizingMaskIntoConstraints = NO;
    [self.sidebarView addSubview:self.tabIndicator];

    self.indicatorTopConstraint = [self.tabIndicator.centerYAnchor constraintEqualToAnchor:self.tabRpBtn.centerYAnchor];

    [NSLayoutConstraint activateConstraints:@[
        [railLogo.topAnchor constraintEqualToAnchor:safe.topAnchor constant:14.0],
        [railLogo.centerXAnchor constraintEqualToAnchor:self.sidebarView.centerXAnchor],
        [railLogo.widthAnchor constraintEqualToConstant:44.0],
        [railLogo.heightAnchor constraintEqualToConstant:40.0],

        [self.tabStoryBtn.topAnchor constraintEqualToAnchor:railLogo.bottomAnchor constant:24.0],
        [self.tabStoryBtn.centerXAnchor constraintEqualToAnchor:self.sidebarView.centerXAnchor],

        [self.tabOnlineBtn.topAnchor constraintEqualToAnchor:self.tabStoryBtn.bottomAnchor constant:12.0],
        [self.tabOnlineBtn.centerXAnchor constraintEqualToAnchor:self.sidebarView.centerXAnchor],

        [self.tabRpBtn.topAnchor constraintEqualToAnchor:self.tabOnlineBtn.bottomAnchor constant:12.0],
        [self.tabRpBtn.centerXAnchor constraintEqualToAnchor:self.sidebarView.centerXAnchor],

        [self.tabIndicator.leadingAnchor constraintEqualToAnchor:self.sidebarView.leadingAnchor constant:4.0],
        [self.tabIndicator.widthAnchor constraintEqualToConstant:3.5],
        [self.tabIndicator.heightAnchor constraintEqualToConstant:30.0],
        self.indicatorTopConstraint,

        [cfgBtn.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-12.0],
        [cfgBtn.centerXAnchor constraintEqualToAnchor:self.sidebarView.centerXAnchor],
        [srvBtn.bottomAnchor constraintEqualToAnchor:cfgBtn.topAnchor constant:-10.0],
        [srvBtn.centerXAnchor constraintEqualToAnchor:self.sidebarView.centerXAnchor],
        [filesBtn.bottomAnchor constraintEqualToAnchor:srvBtn.topAnchor constant:-10.0],
        [filesBtn.centerXAnchor constraintEqualToAnchor:self.sidebarView.centerXAnchor]
    ]];

    // Top-right Account Avatar Pill
    self.accountPillBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    self.accountPillBtn.translatesAutoresizingMaskIntoConstraints = NO;
    self.accountPillBtn.backgroundColor = [UIColor colorWithRed:0.10 green:0.11 blue:0.15 alpha:0.86];
    self.accountPillBtn.layer.cornerRadius = 18.0;
    self.accountPillBtn.layer.borderWidth = 1.0;
    self.accountPillBtn.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    [self.accountPillBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.accountPillBtn.titleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightBold];
    self.accountPillBtn.contentEdgeInsets = UIEdgeInsetsMake(8, 14, 8, 14);
    [self.accountPillBtn setTitle:@"AKUN · Warga Baru" forState:UIControlStateNormal];
    [self.accountPillBtn addTarget:self action:@selector(openAccountModal) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.accountPillBtn];

    // Center Hero Container
    UIStackView *heroStack = [[UIStackView alloc] init];
    heroStack.axis = UILayoutConstraintAxisVertical;
    heroStack.alignment = UIStackViewAlignmentCenter;
    heroStack.spacing = 12.0;
    heroStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:heroStack];

    self.heroEmblemLabel = [[UILabel alloc] init];
    self.heroEmblemLabel.text = @"NEOCITY";
    self.heroEmblemLabel.font = [UIFont systemFontOfSize:46.0 weight:UIFontWeightBlack];
    self.heroEmblemLabel.textColor = [UIColor whiteColor];
    [heroStack addArrangedSubview:self.heroEmblemLabel];

    self.heroTitleLabel = [[UILabel alloc] init];
    self.heroTitleLabel.text = @"ROLEPLAY INDONESIA · DEDICATED SERVER";
    self.heroTitleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
    self.heroTitleLabel.textColor = [UIColor colorWithWhite:0.88 alpha:0.9];
    [heroStack addArrangedSubview:self.heroTitleLabel];

    // Big White "▶ MAIN" Button with Amber Bottom Accent (like Screenshot 1)
    self.mainPlayButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.mainPlayButton setTitle:@"▶  MAIN" forState:UIControlStateNormal];
    [self.mainPlayButton setTitleColor:[UIColor colorWithRed:0.06 green:0.06 blue:0.08 alpha:1.0] forState:UIControlStateNormal];
    self.mainPlayButton.titleLabel.font = [UIFont systemFontOfSize:20.0 weight:UIFontWeightBlack];
    self.mainPlayButton.backgroundColor = [UIColor whiteColor];
    self.mainPlayButton.layer.cornerRadius = 10.0;
    self.mainPlayButton.layer.shadowColor = [UIColor blackColor].CGColor;
    self.mainPlayButton.layer.shadowOpacity = 0.35;
    self.mainPlayButton.layer.shadowRadius = 12.0;
    self.mainPlayButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.mainPlayButton addTarget:self action:@selector(playTapped) forControlEvents:UIControlEventTouchUpInside];

    UIView *amberBar = [[UIView alloc] init];
    amberBar.backgroundColor = [UIColor colorWithRed:0.98 green:0.68 blue:0.10 alpha:1.0];
    amberBar.userInteractionEnabled = NO;
    amberBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.mainPlayButton addSubview:amberBar];
    [NSLayoutConstraint activateConstraints:@[
        [self.mainPlayButton.widthAnchor constraintEqualToConstant:260.0],
        [self.mainPlayButton.heightAnchor constraintEqualToConstant:52.0],
        [amberBar.leadingAnchor constraintEqualToAnchor:self.mainPlayButton.leadingAnchor],
        [amberBar.trailingAnchor constraintEqualToAnchor:self.mainPlayButton.trailingAnchor],
        [amberBar.bottomAnchor constraintEqualToAnchor:self.mainPlayButton.bottomAnchor],
        [amberBar.heightAnchor constraintEqualToConstant:4.0]
    ]];
    [heroStack addArrangedSubview:self.mainPlayButton];

    // Status row under MAIN button
    UIStackView *statusRow = [[UIStackView alloc] init];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.spacing = 8.0;
    statusRow.alignment = UIStackViewAlignmentCenter;

    self.badgePillLabel = [[UILabel alloc] init];
    self.badgePillLabel.text = @" RP SERVER ";
    self.badgePillLabel.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightHeavy];
    self.badgePillLabel.textColor = [UIColor whiteColor];
    self.badgePillLabel.backgroundColor = [UIColor colorWithRed:0.68 green:0.10 blue:0.14 alpha:0.95];
    self.badgePillLabel.layer.cornerRadius = 5.0;
    self.badgePillLabel.clipsToBounds = YES;

    self.statusSubtitleLabel = [[UILabel alloc] init];
    self.statusSubtitleLabel.text = @"Memeriksa server & file GTAV...";
    self.statusSubtitleLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightSemibold];
    self.statusSubtitleLabel.textColor = [UIColor whiteColor];

    [statusRow addArrangedSubview:self.badgePillLabel];
    [statusRow addArrangedSubview:self.statusSubtitleLabel];
    [heroStack addArrangedSubview:statusRow];

    // Footer
    self.footerBrandLabel = [[UILabel alloc] init];
    self.footerBrandLabel.text = @"NEOCITY RP Custom Launcher · Native ARM64 GTA V Engine";
    self.footerBrandLabel.font = [UIFont systemFontOfSize:11.5 weight:UIFontWeightMedium];
    self.footerBrandLabel.textColor = [UIColor colorWithWhite:0.82 alpha:0.75];
    self.footerBrandLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.footerBrandLabel];

    [NSLayoutConstraint activateConstraints:@[
        [self.accountPillBtn.topAnchor constraintEqualToAnchor:safe.topAnchor constant:14.0],
        [self.accountPillBtn.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-18.0],

        [heroStack.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor constant:39.0],
        [heroStack.centerYAnchor constraintEqualToAnchor:self.view.centerYAnchor constant:-6.0],

        [self.footerBrandLabel.centerXAnchor constraintEqualToAnchor:heroStack.centerXAnchor],
        [self.footerBrandLabel.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10.0]
    ]];
}

#pragma mark - Tab Switching

- (void)tapStory { [self selectTab:GTALaunchTabStory]; }
- (void)tapOnline { [self selectTab:GTALaunchTabOnline]; }
- (void)tapRoleplay { [self selectTab:GTALaunchTabRoleplay]; }

- (void)selectTab:(GTALaunchTab)tab {
    self.activeTab = tab;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *srvName = [ud stringForKey:@"nc_server_name"] ?: @"NEOCITY RP";

    UIButton *targetBtn = self.tabRpBtn;
    if (tab == GTALaunchTabStory) {
        targetBtn = self.tabStoryBtn;
        self.heroGradient.colors = @[
            (id)[UIColor colorWithRed:0.06 green:0.18 blue:0.12 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.03 green:0.05 blue:0.07 alpha:1.0].CGColor
        ];
        self.heroEmblemLabel.text = @"GTA V";
        self.heroTitleLabel.text = @"STORY MODE · OFFLINE SINGLEPLAYER";
        self.badgePillLabel.text = @" STORY ";
        self.badgePillLabel.backgroundColor = [UIColor colorWithRed:0.10 green:0.55 blue:0.32 alpha:1.0];
    } else if (tab == GTALaunchTabOnline) {
        targetBtn = self.tabOnlineBtn;
        self.heroGradient.colors = @[
            (id)[UIColor colorWithRed:0.07 green:0.16 blue:0.34 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.03 green:0.05 blue:0.10 alpha:1.0].CGColor
        ];
        self.heroEmblemLabel.text = @"GTA ONLINE";
        self.heroTitleLabel.text = @"COMMUNITY RELAY / P2P MULTIPLAYER";
        self.badgePillLabel.text = @" ONLINE ";
        self.badgePillLabel.backgroundColor = [UIColor colorWithRed:0.14 green:0.42 blue:0.82 alpha:1.0];
    } else {
        targetBtn = self.tabRpBtn;
        self.heroGradient.colors = @[
            (id)[UIColor colorWithRed:0.58 green:0.06 blue:0.08 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.22 green:0.03 blue:0.06 alpha:1.0].CGColor,
            (id)[UIColor colorWithRed:0.07 green:0.02 blue:0.04 alpha:1.0].CGColor
        ];
        self.heroEmblemLabel.text = srvName.uppercaseString;
        self.heroTitleLabel.text = @"ROLEPLAY SERVER · FIVEM-STYLE NUI + VOICE";
        self.badgePillLabel.text = @" ROLEPLAY ";
        self.badgePillLabel.backgroundColor = [UIColor colorWithRed:0.78 green:0.10 blue:0.14 alpha:1.0];
    }

    self.indicatorTopConstraint.active = NO;
    self.indicatorTopConstraint = [self.tabIndicator.centerYAnchor constraintEqualToAnchor:targetBtn.centerYAnchor];
    self.indicatorTopConstraint.active = YES;
    [UIView animateWithDuration:0.18 animations:^{ [self.sidebarView layoutIfNeeded]; }];
    [self updateStatusLine];
}

- (void)updateStatusLine {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *relay = [ud stringForKey:@"nc_relay_addr"] ?: @"10.88.0.1:7788";
    NSString *fileTxt = (self.lastScan && self.lastScan.hasCommonRpf)
        ? [NSString stringWithFormat:@"GTAV Ready (%@)", GTAFormatBytes(self.lastScan.totalBytes)]
        : @"File GTAV belum ditemukan (tap FILE)";

    if (self.activeTab == GTALaunchTabRoleplay) {
        NSString *srvTxt = self.serverOnline
            ? [NSString stringWithFormat:@"Server Online (%ld warga) · %@", (long)self.onlinePlayers, relay]
            : [NSString stringWithFormat:@"Relay: %@ · %@", relay, fileTxt];
        self.statusSubtitleLabel.text = srvTxt;
    } else {
        self.statusSubtitleLabel.text = fileTxt;
    }
    [self.accountPillBtn setTitle:[NSString stringWithFormat:@"AKUN · %@", self.characterName] forState:UIControlStateNormal];
}

#pragma mark - Live NEOCITY RP Backend Polling

- (void)pollRoleplayServer {
    NSString *apiBase = [[NSUserDefaults standardUserDefaults] stringForKey:@"nc_api_url"] ?: @"";
    if (apiBase.length == 0) return;
    NSURL *statusURL = [NSURL URLWithString:[apiBase stringByAppendingString:@"/api/public/status"]];
    if (!statusURL) return;

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    cfg.timeoutIntervalForRequest = 4.0;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg];

    [[sess dataTaskWithURL:statusURL completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data) return;
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![json isKindOfClass:[NSDictionary class]]) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.serverOnline = YES;
            NSNumber *online = json[@"onlinePlayers"] ?: json[@"playersOnline"] ?: json[@"online"];
            self.onlinePlayers = online ? online.integerValue : 1;
            [self updateStatusLine];
        });
    }] resume];
}

#pragma mark - Account, Server, Files & Settings Modals

- (void)openAccountModal {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *srvName = [ud stringForKey:@"nc_server_name"] ?: @"NEOCITY RP";
    NSString *msg = [NSString stringWithFormat:
        @"Server: %@\nAkun: %@\nStatus: %@\nKarakter IC: %@\nJob: %@\nTunai: $%ld | Bank: $%ld",
        srvName, self.accountDisplayName, self.accountRoleStatus,
        self.characterName, self.characterJob, (long)self.cashBalance, (long)self.bankBalance];

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"AKUN %@", srvName.uppercaseString]
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Nama Karakter IC (misal: Domas)";
        tf.text = self.characterName;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"Simpan & Login Server" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *name = ac.textFields.firstObject.text;
        if (name.length > 0) {
            self.characterName = name;
            self.accountDisplayName = name;
            self.accountRoleStatus = @"Warga Aktif";
            [ud setObject:name forKey:@"nc_char_name"];
            [ud synchronize];
            [self updateStatusLine];
            [self pollRoleplayServer];
        }
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Tutup" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)openServerModal {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Konfigurasi Server Roleplay"
                                                                message:@"Hubungkan ke server NEOCITY RP milikmu (PC LAN / VPS WireGuard)."
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Nama Kota (misal NEOCITY RP)";
        tf.text = [ud stringForKey:@"nc_server_name"];
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"API Backend (misal http://10.88.0.1:3001)";
        tf.text = [ud stringForKey:@"nc_api_url"];
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Relay UDP 7788 (misal 10.88.0.1:7788)";
        tf.text = [ud stringForKey:@"nc_relay_addr"];
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Join Password Relay";
        tf.text = [ud stringForKey:@"nc_relay_pass"];
    }];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.placeholder = @"Custom NUI URL (kosong = FiveM HUD bawaan)";
        tf.text = [ud stringForKey:@"nc_nui_url"];
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"Simpan" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [ud setObject:(ac.textFields[0].text.length ? ac.textFields[0].text : @"NEOCITY RP") forKey:@"nc_server_name"];
        [ud setObject:(ac.textFields[1].text ?: @"") forKey:@"nc_api_url"];
        [ud setObject:(ac.textFields[2].text ?: @"") forKey:@"nc_relay_addr"];
        [ud setObject:(ac.textFields[3].text ?: @"") forKey:@"nc_relay_pass"];
        [ud setObject:(ac.textFields[4].text ?: @"") forKey:@"nc_nui_url"];
        [ud synchronize];
        [self selectTab:self.activeTab];
        [self pollRoleplayServer];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Batal" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)openFilesModal {
    GTAGameScanResult *s = self.lastScan;
    NSString *msg = s
        ? [NSString stringWithFormat:@"Folder: Files > On My iPhone > GTA V > GTAV\ncommon.rpf: %@ | x64: %ld/23\nupdate.rpf: %@ | ScriptHook: %ld | Mods: %ld\nTotal: %@",
            s.hasCommonRpf ? @"OK" : @"TIDAK ADA", (long)s.x64ArchiveCount,
            s.hasUpdateRpf ? @"OK" : @"Tidak ada", (long)s.scriptModCount, (long)s.dlcModCount,
            GTAFormatBytes(s.totalBytes)]
        : @"Sedang memindai...";

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"File Game GTAV & Mod"
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"Import Folder GTAV" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self importGameFolderTapped];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Import Script / Mod (.dll/.asi/.rpf)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self importModTapped];
    }]];
    if (s && s.hasUnsafeMultisample) {
        [ac addAction:[UIAlertAction actionWithTitle:@"Hapus -multiSample (Fix Glitch Apple GPU)" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [self fixMsaaTapped];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"Rescan" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [self refreshGameFiles];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Tutup" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)openSettingsModal {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSInteger fps = [ud integerForKey:@"fps"] ?: 60;
    BOOL mfx = [ud boolForKey:@"metalfx"];
    BOOL shv = [ud boolForKey:@"scripthook"];
    NSString *msg = [NSString stringWithFormat:@"FPS: %ld | MetalFX: %@ | ScriptHookV: %@",
                     (long)fps, mfx ? @"ON" : @"OFF", shv ? @"ON" : @"OFF"];

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Pengaturan Engine & Metal"
                                                                message:msg
                                                         preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"Set FPS 60 (Recommended)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [ud setInteger:60 forKey:@"fps"]; [ud synchronize];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Set FPS 30 (Hemat Baterai)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [ud setInteger:30 forKey:@"fps"]; [ud synchronize];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:(mfx ? @"Matikan MetalFX" : @"Nyalakan MetalFX") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [ud setBool:!mfx forKey:@"metalfx"]; [ud synchronize];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:(shv ? @"Matikan ScriptHookV" : @"Nyalakan ScriptHookV") style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [ud setBool:!shv forKey:@"scripthook"]; [ud synchronize];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Tutup" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

#pragma mark - File Scanning & Document Picker

- (void)refreshGameFiles {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        GTAGameScanResult *scan = GTAScanGameDirectory();
        dispatch_async(dispatch_get_main_queue(), ^{
            self.lastScan = scan;
            [self updateStatusLine];
        });
    });
}

- (void)importGameFolderTapped {
    self.pickerMode = GTAPickerModeGameFolder;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeFolder, UTTypeData]];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)importModTapped {
    self.pickerMode = GTAPickerModeModOrScript;
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[UTTypeData, UTTypeArchive]];
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (urls.count == 0) return;
    GTAPickerMode mode = self.pickerMode;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *gameDir = GTAGameDir();
        NSString *scriptsDir = [gameDir stringByAppendingPathComponent:@"scripts"];
        NSString *modsDir = [gameDir stringByAppendingPathComponent:@"mods"];
        [fm createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:scriptsDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:modsDir withIntermediateDirectories:YES attributes:nil error:nil];

        for (NSURL *url in urls) {
            BOOL scoped = [url startAccessingSecurityScopedResource];
            BOOL isDir = NO;
            [fm fileExistsAtPath:url.path isDirectory:&isDir];
            if (mode == GTAPickerModeGameFolder && isDir) {
                for (NSString *child in [fm contentsOfDirectoryAtPath:url.path error:nil]) {
                    NSString *dst = [gameDir stringByAppendingPathComponent:child];
                    [fm removeItemAtPath:dst error:nil];
                    [fm copyItemAtPath:[url.path stringByAppendingPathComponent:child] toPath:dst error:nil];
                }
            } else {
                NSString *ext = url.lastPathComponent.pathExtension.lowercaseString;
                NSString *targetDir = (mode == GTAPickerModeModOrScript)
                    ? (([ext isEqualToString:@"dll"] || [ext isEqualToString:@"asi"]) ? scriptsDir : modsDir)
                    : gameDir;
                NSString *dst = [targetDir stringByAppendingPathComponent:url.lastPathComponent];
                [fm removeItemAtPath:dst error:nil];
                [fm copyItemAtPath:url.path toPath:dst error:nil];
            }
            if (scoped) [url stopAccessingSecurityScopedResource];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self refreshGameFiles]; });
    });
}

- (void)fixMsaaTapped {
    NSString *path = GTACommandlinePath();
    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!content) return;
    NSRegularExpression *rx = [NSRegularExpression regularExpressionWithPattern:@"-multiSample(\\s+\\d+)?"
                                                                        options:NSRegularExpressionCaseInsensitive
                                                                          error:nil];
    NSString *cleaned = [rx stringByReplacingMatchesInString:content options:0 range:NSMakeRange(0, content.length) withTemplate:@""];
    [cleaned writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [self refreshGameFiles];
}

#pragma mark - Launch Engine

- (void)playTapped {
    if (self.lastScan && !self.lastScan.hasCommonRpf) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"File GTAV Belum Ada"
                             message:@"common.rpf belum ditemukan di Files > On My iPhone > GTA V Custom > GTAV.\nSilakan Import Folder GTAV terlebih dahulu."
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Import Folder GTAV" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [self importGameFolderTapped];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Tetap Jalankan" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [self executeEngineBoot];
        }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Batal" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self executeEngineBoot];
}

- (void)executeEngineBoot {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    BOOL attachNui = (self.activeTab == GTALaunchTabRoleplay);
    if (attachNui) {
        [ud setBool:YES forKey:@"scripthook"];
        [ud synchronize];
    }

    UIWindow *targetWindow = self.hostVC.view.window ?: self.view.window;
    UIViewController *stockPresenter = self.presentingViewController;

    NSDictionary *rpConfig = @{
        @"serverName": [ud stringForKey:@"nc_server_name"] ?: @"NEOCITY RP",
        @"apiUrl": [ud stringForKey:@"nc_api_url"] ?: @"",
        @"relay": [ud stringForKey:@"nc_relay_addr"] ?: @"",
        @"nuiUrl": [ud stringForKey:@"nc_nui_url"] ?: @"",
        @"characterName": self.characterName ?: @"Warga Baru",
        @"job": self.characterJob ?: @"Warga",
        @"cash": @(self.cashBalance),
        @"bank": @(self.bankBalance),
        @"onlinePlayers": @(self.onlinePlayers),
        @"scriptMods": @(self.lastScan ? self.lastScan.scriptModCount : 0)
    };

    GTAPlayBlock playBlock = self.onPlay;
    self.onPlay = nil;
    [self dismissViewControllerAnimated:NO completion:^{
        void (^finishBoot)(void) = ^{
            if (playBlock) playBlock();
            if (attachNui && targetWindow) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [[GTARoleplayOverlayManager shared] attachToWindow:targetWindow config:rpConfig];
                });
            }
        };
        if (stockPresenter && stockPresenter.presentingViewController) {
            [stockPresenter dismissViewControllerAnimated:NO completion:finishBoot];
        } else {
            finishBoot();
        }
    }];
}

@end

#pragma mark - Crash-Proof Runtime Hook Installation

static id CustomInitWithPlayHost(id self, SEL _cmd, GTAPlayBlock onPlay, UIViewController *host) {
    id inst = ((id (*)(id, SEL, id, id))gOrigInitWithPlayHost)(self, _cmd, onPlay, host);
    if (inst) {
        objc_setAssociatedObject(inst, kGTAPlayBlockKey, [onPlay copy], OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(inst, kGTAHostVCKey, host, OBJC_ASSOCIATION_ASSIGN);
        objc_setAssociatedObject(inst, kGTACustomShownKey, @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return inst;
}

static void CustomLauncherViewDidAppear(id self, SEL _cmd, BOOL animated) {
    if (gOrigViewDidAppear) {
        ((void (*)(id, SEL, BOOL))gOrigViewDidAppear)(self, _cmd, animated);
    }
    NSNumber *alreadyShown = objc_getAssociatedObject(self, kGTACustomShownKey);
    if (alreadyShown.boolValue) return;
    objc_setAssociatedObject(self, kGTACustomShownKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    GTAPlayBlock playBlock = objc_getAssociatedObject(self, kGTAPlayBlockKey);
    UIViewController *host = objc_getAssociatedObject(self, kGTAHostVCKey);
    if (!playBlock || ![self isKindOfClass:[UIViewController class]]) return;

    UIViewController *stockVC = (UIViewController *)self;
    GTACustomLauncherViewController *customVC = [[GTACustomLauncherViewController alloc] initWithPlay:playBlock host:host];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!stockVC.presentedViewController) {
            [stockVC presentViewController:customVC animated:NO completion:nil];
        }
    });
}

__attribute__((constructor))
static void InstallCustomLauncherHook(void) {
    Class launcherCls = objc_getClass("MPLauncherViewController");
    if (!launcherCls) return;
    Method initM = class_getInstanceMethod(launcherCls, sel_registerName("initWithPlay:host:"));
    if (initM) gOrigInitWithPlayHost = method_setImplementation(initM, (IMP)CustomInitWithPlayHost);
    Method appearM = class_getInstanceMethod(launcherCls, sel_registerName("viewDidAppear:"));
    if (appearM) {
        gOrigViewDidAppear = method_setImplementation(appearM, (IMP)CustomLauncherViewDidAppear);
    } else {
        class_addMethod(launcherCls, sel_registerName("viewDidAppear:"), (IMP)CustomLauncherViewDidAppear, "v@:B");
    }
}
