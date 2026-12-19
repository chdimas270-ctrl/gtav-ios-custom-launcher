// CustomLauncher.mm
// Custom iOS Launcher + FiveM-Style WKWebView NUI Overlay for the existing ARM64 GTA V iOS engine
// (RAGE + DXMT/WineMetal + libgtacompat.dylib + ScriptHookV.dylib).
// Hooks -[MPLauncherViewController initWithPlay:host:] to provide Story, Online (Host/Community),
// and Roleplay (FiveM-Style NUI + Dedicated RP Relay) modes while loading local GTAV .rpf files.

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

typedef NS_ENUM(NSInteger, GTALaunchMode) {
    GTALaunchModeStory = 0,
    GTALaunchModeOnline = 1,
    GTALaunchModeRoleplay = 2
};

#pragma mark - Game File Scanner Model

@interface GTAGameScanResult : NSObject
@property (nonatomic, copy) NSString *gameDirPath;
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
    if (gb >= 1.0) {
        return [NSString stringWithFormat:@"%.2f GB", gb];
    }
    double mb = (double)bytes / (1024.0 * 1024.0);
    return [NSString stringWithFormat:@"%.1f MB", mb];
}

static GTAGameScanResult *GTAScanGameDirectory(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *gameDir = GTAGameDir();
    [fm createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];

    GTAGameScanResult *res = [[GTAGameScanResult alloc] init];
    res.gameDirPath = gameDir;
    res.hasCommonRpf = [fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"common.rpf"]];
    res.hasUpdateRpf = [fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"update/update.rpf"]];
    res.hasUpdate2Rpf = [fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:@"update/update2.rpf"]];

    NSInteger x64Count = 0;
    for (char c = 'a'; c <= 'w'; c++) {
        NSString *name = [NSString stringWithFormat:@"x64%c.rpf", c];
        if ([fm fileExistsAtPath:[gameDir stringByAppendingPathComponent:name]]) {
            x64Count++;
        }
    }
    res.x64ArchiveCount = x64Count;

    NSString *scriptsDir = [gameDir stringByAppendingPathComponent:@"scripts"];
    NSArray<NSString *> *scriptItems = [fm contentsOfDirectoryAtPath:scriptsDir error:nil];
    NSInteger sCount = 0;
    for (NSString *item in scriptItems) {
        NSString *ext = item.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"dll"] || [ext isEqualToString:@"asi"]) {
            sCount++;
        }
    }
    res.scriptModCount = sCount;

    NSString *modsDir = [gameDir stringByAppendingPathComponent:@"mods"];
    NSArray<NSString *> *modItems = [fm contentsOfDirectoryAtPath:modsDir error:nil];
    res.dlcModCount = (NSInteger)modItems.count;

    NSString *cmdline = [NSString stringWithContentsOfFile:GTACommandlinePath()
                                                  encoding:NSUTF8StringEncoding
                                                     error:nil];
    if (cmdline && [cmdline rangeOfString:@"-multiSample" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        res.hasUnsafeMultisample = YES;
    }

    unsigned long long total = 0;
    NSURL *dirURL = [NSURL fileURLWithPath:gameDir];
    NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:dirURL
                                          includingPropertiesForKeys:@[NSURLFileSizeKey, NSURLIsRegularFileKey]
                                                             options:NSDirectoryEnumerationSkipsHiddenFiles
                                                        errorHandler:nil];
    for (NSURL *fileURL in enumerator) {
        NSNumber *isFile = nil;
        [fileURL getResourceValue:&isFile forKey:NSURLIsRegularFileKey error:nil];
        if (isFile.boolValue) {
            NSNumber *size = nil;
            [fileURL getResourceValue:&size forKey:NSURLFileSizeKey error:nil];
            total += size.unsignedLongLongValue;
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
    // Always allow tapping the floating RP Menu toggle button
    if (self.toggleButton && !self.toggleButton.hidden) {
        CGPoint btnPoint = [self convertPoint:point toView:self.toggleButton];
        if ([self.toggleButton pointInside:btnPoint withEvent:event]) {
            return self.toggleButton;
        }
    }
    // When FiveM NUI focus is active (loading screen, phone, inventory, pause), route touches to WKWebView
    if (self.nuiFocused && self.webView && !self.webView.hidden) {
        return [super hitTest:point withEvent:event];
    }
    // Otherwise pass touches directly through to the GTA V Metal viewport below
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
    container.nuiFocused = YES; // Start focused for FiveM-style loading screen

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

    // Compact floating RP Menu button (top-right) so user can toggle FiveM NUI Phone/Inventory/Pause anytime
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:@"RP NUI" forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
    btn.backgroundColor = [UIColor colorWithRed:0.08 green:0.10 blue:0.14 alpha:0.82];
    btn.layer.cornerRadius = 8.0;
    btn.layer.borderWidth = 1.0;
    btn.layer.borderColor = [UIColor colorWithRed:0.25 green:0.75 blue:1.0 alpha:0.65].CGColor;
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    [btn addTarget:self action:@selector(toggleNuiMenuTapped) forControlEvents:UIControlEventTouchUpInside];
    [container addSubview:btn];

    UILayoutGuide *safe = container.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [btn.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10.0],
        [btn.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12.0],
        [btn.widthAnchor constraintEqualToConstant:68.0],
        [btn.heightAnchor constraintEqualToConstant:30.0]
    ]];

    container.webView = wv;
    container.toggleButton = btn;
    self.overlayView = container;
    self.webView = wv;
    self.toggleButton = btn;
    [window addSubview:container];

    // Load custom remote NUI URL if provided, otherwise bundled Payload/GTAV.app/custom-nui/index.html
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
        NSString *fallback = @"<html><body style='margin:0;background:transparent;color:#fff;font-family:-apple-system'>"
                              "<div style='position:fixed;top:12px;left:12px;background:rgba(10,14,22,0.8);padding:8px 12px;border-radius:8px;font-size:12px'>"
                              "RP NUI Active (custom-nui/index.html missing)</div></body></html>";
        [wv loadHTMLString:fallback baseURL:nil];
        container.nuiFocused = NO;
    }
}

- (void)toggleNuiMenuTapped {
    BOOL nextFocus = !self.overlayView.nuiFocused;
    self.overlayView.nuiFocused = nextFocus;
    [self sendNUIMessage:@{
        @"type": @"toggleMenu",
        @"open": @(nextFocus)
    }];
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
    [self sendNUIMessage:@{
        @"type": @"initSession",
        @"config": self.sessionConfig ?: @{}
    }];
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.name isEqualToString:@"rpNui"]) return;
    if (![message.body isKindOfClass:[NSDictionary class]]) return;

    NSDictionary *body = (NSDictionary *)message.body;
    NSString *action = body[@"action"];

    if ([action isEqualToString:@"setFocus"]) {
        BOOL focused = [body[@"focused"] boolValue];
        self.overlayView.nuiFocused = focused;
    } else if ([action isEqualToString:@"dismissLoading"]) {
        self.overlayView.nuiFocused = NO;
    } else if ([action isEqualToString:@"getConfig"]) {
        [self sendNUIMessage:@{
            @"type": @"initSession",
            @"config": self.sessionConfig ?: @{}
        }];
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

#pragma mark - Custom Launcher View Controller

typedef NS_ENUM(NSInteger, GTAPickerMode) {
    GTAPickerModeGameFolder = 0,
    GTAPickerModeModOrScript = 1
};

@interface GTACustomLauncherViewController : UIViewController <UIDocumentPickerDelegate>
@property (nonatomic, copy) GTAPlayBlock onPlay;
@property (nonatomic, weak) UIViewController *hostVC;
@property (nonatomic, strong) GTAGameScanResult *lastScan;
@property (nonatomic, assign) GTAPickerMode pickerMode;

// UI elements
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) UISegmentedControl *modeControl;
@property (nonatomic, strong) UILabel *modeHintLabel;
@property (nonatomic, strong) UIButton *playButton;

// Game files card
@property (nonatomic, strong) UILabel *statusBadge;
@property (nonatomic, strong) UILabel *filesDetailLabel;
@property (nonatomic, strong) UIButton *fixMsaaButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;

// Roleplay card (FiveM-Style NUI + Dedicated RP Relay)
@property (nonatomic, strong) UIView *roleplayCard;
@property (nonatomic, strong) UITextField *rpServerNameField;
@property (nonatomic, strong) UITextField *rpRelayField;
@property (nonatomic, strong) UITextField *rpPasswordField;
@property (nonatomic, strong) UITextField *rpNuiUrlField;
@property (nonatomic, strong) UITextField *rpCharacterField;
@property (nonatomic, strong) UISwitch *rpNuiOverlaySwitch;

// Online Host / Community card
@property (nonatomic, strong) UIView *onlineCard;
@property (nonatomic, strong) UITextField *serverField;
@property (nonatomic, strong) UITextField *passwordField;

// Graphics / Engine card
@property (nonatomic, strong) UISegmentedControl *fpsControl;
@property (nonatomic, strong) UISwitch *metalFxSwitch;
@property (nonatomic, strong) UISwitch *fpsCounterSwitch;
@property (nonatomic, strong) UISwitch *metalHudSwitch;
@property (nonatomic, strong) UISwitch *scriptHookSwitch;
@end

@implementation GTACustomLauncherViewController

- (instancetype)initWithPlay:(GTAPlayBlock)onPlay host:(UIViewController *)host {
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        _onPlay = [onPlay copy];
        _hostVC = host;
        self.modalPresentationStyle = UIModalPresentationFullScreen;
    }
    return self;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (BOOL)prefersStatusBarHidden {
    return YES;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.09 alpha:1.0];
    [self buildUI];
    [self loadSavedSettings];
    [self updateModeUI];
    [self refreshGameFiles];
}

- (UIView *)makeCardWithTitle:(NSString *)title accent:(UIColor *)accent {
    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor colorWithRed:0.11 green:0.13 blue:0.17 alpha:1.0];
    card.layer.cornerRadius = 14.0;
    card.layer.borderWidth = 1.0;
    card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.08].CGColor;
    card.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *inner = [[UIStackView alloc] init];
    inner.axis = UILayoutConstraintAxisVertical;
    inner.spacing = 10.0;
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    inner.tag = 9001;
    [card addSubview:inner];

    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:card.topAnchor constant:14.0],
        [inner.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [inner.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],
        [inner.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0]
    ]];

    if (title.length > 0) {
        UILabel *lbl = [[UILabel alloc] init];
        lbl.text = title.uppercaseString;
        lbl.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightBold];
        lbl.textColor = accent ?: [UIColor colorWithRed:0.45 green:0.78 blue:1.0 alpha:1.0];
        [inner addArrangedSubview:lbl];
    }
    return card;
}

- (UITextField *)makeTextField:(NSString *)placeholder secure:(BOOL)secure {
    UITextField *tf = [[UITextField alloc] init];
    tf.placeholder = placeholder;
    tf.borderStyle = UITextBorderStyleRoundedRect;
    tf.backgroundColor = [UIColor colorWithWhite:0.18 alpha:1.0];
    tf.textColor = [UIColor whiteColor];
    tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
    tf.autocorrectionType = UITextAutocorrectionTypeNo;
    tf.secureTextEntry = secure;
    [tf addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventEditingDidEnd];
    return tf;
}

- (UIView *)makeToggleRow:(NSString *)labelText switchOut:(UISwitch * __strong *)outSwitch action:(SEL)action {
    UIStackView *row = [[UIStackView alloc] init];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 12.0;

    UILabel *lbl = [[UILabel alloc] init];
    lbl.text = labelText;
    lbl.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightMedium];
    lbl.textColor = [UIColor whiteColor];
    lbl.numberOfLines = 0;

    UISwitch *sw = [[UISwitch alloc] init];
    sw.onTintColor = [UIColor colorWithRed:0.15 green:0.72 blue:0.45 alpha:1.0];
    [sw addTarget:self action:action forControlEvents:UIControlEventValueChanged];
    *outSwitch = sw;

    [row addArrangedSubview:lbl];
    [row addArrangedSubview:sw];
    return row;
}

- (UIButton *)makeButtonWithTitle:(NSString *)title color:(UIColor *)color action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:title forState:UIControlStateNormal];
    [btn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    btn.titleLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    btn.backgroundColor = color;
    btn.layer.cornerRadius = 10.0;
    btn.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)buildUI {
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:self.scrollView];

    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 16.0;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:self.stack];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],

        [self.stack.topAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.topAnchor constant:20.0],
        [self.stack.leadingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.leadingAnchor constant:20.0],
        [self.stack.trailingAnchor constraintEqualToAnchor:self.scrollView.frameLayoutGuide.trailingAnchor constant:-20.0],
        [self.stack.bottomAnchor constraintEqualToAnchor:self.scrollView.contentLayoutGuide.bottomAnchor constant:-28.0]
    ]];

    // Header
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = @"GTA V iOS Custom Launcher";
    titleLabel.font = [UIFont systemFontOfSize:26.0 weight:UIFontWeightHeavy];
    titleLabel.textColor = [UIColor whiteColor];
    [self.stack addArrangedSubview:titleLabel];

    UILabel *subLabel = [[UILabel alloc] init];
    subLabel.text = @"Native ARM64 RAGE Engine + DXMT/WineMetal + FiveM-Style WKWebView NUI";
    subLabel.font = [UIFont systemFontOfSize:13.0 weight:UIFontWeightRegular];
    subLabel.textColor = [UIColor colorWithWhite:0.72 alpha:1.0];
    subLabel.numberOfLines = 0;
    [self.stack addArrangedSubview:subLabel];

    // Mode Selector Card
    UIView *modeCard = [self makeCardWithTitle:@"Game Mode" accent:[UIColor colorWithRed:0.98 green:0.65 blue:0.25 alpha:1.0]];
    UIStackView *modeInner = (UIStackView *)[modeCard viewWithTag:9001];

    self.modeControl = [[UISegmentedControl alloc] initWithItems:@[@"Story / Solo", @"Online (Host)", @"Roleplay (NUI)"]];
    self.modeControl.selectedSegmentIndex = GTALaunchModeRoleplay;
    [self.modeControl addTarget:self action:@selector(modeChanged) forControlEvents:UIControlEventValueChanged];
    [modeInner addArrangedSubview:self.modeControl];

    self.modeHintLabel = [[UILabel alloc] init];
    self.modeHintLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightRegular];
    self.modeHintLabel.textColor = [UIColor colorWithWhite:0.78 alpha:1.0];
    self.modeHintLabel.numberOfLines = 0;
    [modeInner addArrangedSubview:self.modeHintLabel];
    [self.stack addArrangedSubview:modeCard];

    // Primary PLAY button
    self.playButton = [self makeButtonWithTitle:@"PLAY ROLEPLAY (FIVEM NUI)"
                                          color:[UIColor colorWithRed:0.12 green:0.65 blue:0.38 alpha:1.0]
                                         action:@selector(playTapped)];
    self.playButton.titleLabel.font = [UIFont systemFontOfSize:18.0 weight:UIFontWeightBold];
    [self.playButton.heightAnchor constraintEqualToConstant:54.0].active = YES;
    [self.stack addArrangedSubview:self.playButton];

    // Roleplay Card (FiveM-Style NUI + Dedicated RP Relay)
    self.roleplayCard = [self makeCardWithTitle:@"Roleplay Server & FiveM-Style NUI"
                                         accent:[UIColor colorWithRed:0.35 green:0.90 blue:0.65 alpha:1.0]];
    UIStackView *rpInner = (UIStackView *)[self.roleplayCard viewWithTag:9001];

    self.rpServerNameField = [self makeTextField:@"City / Server Name (e.g. NEOCITY RP)" secure:NO];
    self.rpRelayField = [self makeTextField:@"Dedicated RP Relay (e.g. 10.88.0.1:7788)" secure:NO];
    self.rpPasswordField = [self makeTextField:@"Server Join Password" secure:YES];
    self.rpNuiUrlField = [self makeTextField:@"Custom NUI URL (kosong = FiveM NUI bawaan)" secure:NO];
    self.rpCharacterField = [self makeTextField:@"Character Name (e.g. Warga Baru)" secure:NO];

    [rpInner addArrangedSubview:self.rpServerNameField];
    [rpInner addArrangedSubview:self.rpRelayField];
    [rpInner addArrangedSubview:self.rpPasswordField];
    [rpInner addArrangedSubview:self.rpNuiUrlField];
    [rpInner addArrangedSubview:self.rpCharacterField];

    UISwitch *swNui = nil;
    [rpInner addArrangedSubview:[self makeToggleRow:@"Enable FiveM-Style WKWebView NUI Overlay" switchOut:&swNui action:@selector(settingsChanged)]];
    self.rpNuiOverlaySwitch = swNui;
    [self.stack addArrangedSubview:self.roleplayCard];

    // Online Host / Community Card
    self.onlineCard = [self makeCardWithTitle:@"Online Host / Community Server (UDP 7788)" accent:nil];
    UIStackView *mpInner = (UIStackView *)[self.onlineCard viewWithTag:9001];
    self.serverField = [self makeTextField:@"Community Server IP:Port (optional)" secure:NO];
    self.passwordField = [self makeTextField:@"Join Password (optional)" secure:YES];
    [mpInner addArrangedSubview:self.serverField];
    [mpInner addArrangedSubview:self.passwordField];
    [self.stack addArrangedSubview:self.onlineCard];

    // Game Files Card
    UIView *filesCard = [self makeCardWithTitle:@"GTAV Game Files (Documents/GTAV)" accent:nil];
    UIStackView *filesInner = (UIStackView *)[filesCard viewWithTag:9001];

    UIStackView *statusRow = [[UIStackView alloc] init];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.spacing = 10.0;
    statusRow.alignment = UIStackViewAlignmentCenter;

    self.statusBadge = [[UILabel alloc] init];
    self.statusBadge.text = @"Scanning Documents/GTAV...";
    self.statusBadge.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightBold];
    self.statusBadge.textColor = [UIColor systemYellowColor];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spinner.color = [UIColor whiteColor];
    [statusRow addArrangedSubview:self.statusBadge];
    [statusRow addArrangedSubview:self.spinner];
    [filesInner addArrangedSubview:statusRow];

    self.filesDetailLabel = [[UILabel alloc] init];
    self.filesDetailLabel.font = [UIFont monospacedSystemFontOfSize:12.5 weight:UIFontWeightRegular];
    self.filesDetailLabel.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    self.filesDetailLabel.numberOfLines = 0;
    [filesInner addArrangedSubview:self.filesDetailLabel];

    UIStackView *fileActions = [[UIStackView alloc] init];
    fileActions.axis = UILayoutConstraintAxisHorizontal;
    fileActions.distribution = UIStackViewDistributionFillEqually;
    fileActions.spacing = 10.0;

    UIButton *importFolderBtn = [self makeButtonWithTitle:@"Import GTAV Folder"
                                                    color:[UIColor colorWithRed:0.18 green:0.42 blue:0.82 alpha:1.0]
                                                   action:@selector(importGameFolderTapped)];
    UIButton *rescanBtn = [self makeButtonWithTitle:@"Rescan Files"
                                              color:[UIColor colorWithWhite:0.24 alpha:1.0]
                                             action:@selector(refreshGameFiles)];
    [fileActions addArrangedSubview:importFolderBtn];
    [fileActions addArrangedSubview:rescanBtn];
    [filesInner addArrangedSubview:fileActions];

    self.fixMsaaButton = [self makeButtonWithTitle:@"Remove Unsafe -multiSample from commandline.txt"
                                             color:[UIColor systemOrangeColor]
                                            action:@selector(fixMsaaTapped)];
    self.fixMsaaButton.hidden = YES;
    [filesInner addArrangedSubview:self.fixMsaaButton];
    [self.stack addArrangedSubview:filesCard];

    // Engine & Graphics Card
    UIView *gfxCard = [self makeCardWithTitle:@"Engine & Metal Graphics" accent:nil];
    UIStackView *gfxInner = (UIStackView *)[gfxCard viewWithTag:9001];

    UILabel *fpsLbl = [[UILabel alloc] init];
    fpsLbl.text = @"Target FPS";
    fpsLbl.font = [UIFont systemFontOfSize:14.0 weight:UIFontWeightMedium];
    fpsLbl.textColor = [UIColor colorWithWhite:0.85 alpha:1.0];
    [gfxInner addArrangedSubview:fpsLbl];

    self.fpsControl = [[UISegmentedControl alloc] initWithItems:@[@"30", @"45", @"60", @"120"]];
    self.fpsControl.selectedSegmentIndex = 2;
    [self.fpsControl addTarget:self action:@selector(settingsChanged) forControlEvents:UIControlEventValueChanged];
    [gfxInner addArrangedSubview:self.fpsControl];

    UISwitch *swMetalFx = nil, *swFps = nil, *swHud = nil, *swShv = nil;
    [gfxInner addArrangedSubview:[self makeToggleRow:@"MetalFX Upscaling (Recommended)" switchOut:&swMetalFx action:@selector(settingsChanged)]];
    [gfxInner addArrangedSubview:[self makeToggleRow:@"In-Game FPS Counter" switchOut:&swFps action:@selector(settingsChanged)]];
    [gfxInner addArrangedSubview:[self makeToggleRow:@"Apple Metal Performance HUD" switchOut:&swHud action:@selector(settingsChanged)]];
    [gfxInner addArrangedSubview:[self makeToggleRow:@"Enable ScriptHookV + .NET 8 RP Scripts" switchOut:&swShv action:@selector(settingsChanged)]];
    self.metalFxSwitch = swMetalFx;
    self.fpsCounterSwitch = swFps;
    self.metalHudSwitch = swHud;
    self.scriptHookSwitch = swShv;

    UIButton *importModBtn = [self makeButtonWithTitle:@"Import Script / Mod (.dll, .asi, .rpf)"
                                                 color:[UIColor colorWithRed:0.32 green:0.28 blue:0.65 alpha:1.0]
                                                action:@selector(importModTapped)];
    [gfxInner addArrangedSubview:importModBtn];
    [self.stack addArrangedSubview:gfxCard];

    // Stock Launcher Fallback
    UIButton *stockBtn = [self makeButtonWithTitle:@"Open Original Stock Launcher (Touch Layout / Host UI)"
                                             color:[UIColor colorWithWhite:0.20 alpha:1.0]
                                            action:@selector(openStockLauncherTapped)];
    [self.stack addArrangedSubview:stockBtn];
}

#pragma mark - Mode Switching & Settings Persistence

- (void)modeChanged {
    [self updateModeUI];
    [self settingsChanged];
}

- (void)updateModeUI {
    GTALaunchMode mode = (GTALaunchMode)self.modeControl.selectedSegmentIndex;
    self.roleplayCard.hidden = (mode != GTALaunchModeRoleplay);
    self.onlineCard.hidden = (mode != GTALaunchModeOnline);

    if (mode == GTALaunchModeRoleplay) {
        self.modeHintLabel.text = @"Mode Roleplay: Memuat engine GTA V ARM64 + ScriptHookV .NET 8 + overlay WKWebView NUI ala FiveM PC (Loading, HUD, Inventory, Phone, Pause) dan terhubung ke Dedicated RP Relay.";
        [self.playButton setTitle:@"PLAY ROLEPLAY (FIVEM NUI)" forState:UIControlStateNormal];
        self.playButton.backgroundColor = [UIColor colorWithRed:0.10 green:0.62 blue:0.46 alpha:1.0];
    } else if (mode == GTALaunchModeOnline) {
        self.modeHintLabel.text = @"Mode Online (Host): Menggunakan sesi P2P Host / Community Server UDP 7788 bawaan engine GTA5_final_fix.";
        [self.playButton setTitle:@"PLAY GTA ONLINE" forState:UIControlStateNormal];
        self.playButton.backgroundColor = [UIColor colorWithRed:0.16 green:0.46 blue:0.84 alpha:1.0];
    } else {
        self.modeHintLabel.text = @"Mode Story / Solo: Memuat GTA V offline langsung dari file Documents/GTAV tanpa overlay RP.";
        [self.playButton setTitle:@"PLAY STORY MODE" forState:UIControlStateNormal];
        self.playButton.backgroundColor = [UIColor colorWithRed:0.12 green:0.65 blue:0.38 alpha:1.0];
    }
}

- (void)loadSavedSettings {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if ([ud objectForKey:@"custom_launch_mode"] != nil) {
        NSInteger savedMode = [ud integerForKey:@"custom_launch_mode"];
        if (savedMode >= 0 && savedMode <= 2) {
            self.modeControl.selectedSegmentIndex = savedMode;
        }
    }

    NSInteger fps = [ud integerForKey:@"fps"];
    if (fps == 30) self.fpsControl.selectedSegmentIndex = 0;
    else if (fps == 45) self.fpsControl.selectedSegmentIndex = 1;
    else if (fps == 120) self.fpsControl.selectedSegmentIndex = 3;
    else self.fpsControl.selectedSegmentIndex = 2;

    self.metalFxSwitch.on = ([ud objectForKey:@"metalfx"] != nil) ? [ud boolForKey:@"metalfx"] : YES;
    self.fpsCounterSwitch.on = [ud boolForKey:@"fpscounter"];
    self.metalHudSwitch.on = [ud boolForKey:@"metalhud"];
    self.scriptHookSwitch.on = ([ud objectForKey:@"scripthook"] != nil) ? [ud boolForKey:@"scripthook"] : YES;

    self.rpServerNameField.text = [ud stringForKey:@"custom_rp_name"] ?: @"NEOCITY RP";
    self.rpRelayField.text = [ud stringForKey:@"custom_rp_relay"] ?: @"10.88.0.1:7788";
    self.rpPasswordField.text = [ud stringForKey:@"custom_rp_password"] ?: @"";
    self.rpNuiUrlField.text = [ud stringForKey:@"custom_rp_nui_url"] ?: @"";
    self.rpCharacterField.text = [ud stringForKey:@"custom_rp_character"] ?: @"Warga Baru";
    self.rpNuiOverlaySwitch.on = ([ud objectForKey:@"custom_rp_nui_enabled"] != nil) ? [ud boolForKey:@"custom_rp_nui_enabled"] : YES;

    self.serverField.text = [ud stringForKey:@"custom_online_server"] ?: @"";
    self.passwordField.text = [ud stringForKey:@"custom_online_password"] ?: @"";
}

- (void)settingsChanged {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    GTALaunchMode mode = (GTALaunchMode)self.modeControl.selectedSegmentIndex;
    [ud setInteger:mode forKey:@"custom_launch_mode"];

    NSArray<NSNumber *> *fpsValues = @[@30, @45, @60, @120];
    NSInteger idx = MAX(0, MIN((NSInteger)fpsValues.count - 1, self.fpsControl.selectedSegmentIndex));
    [ud setInteger:fpsValues[idx].integerValue forKey:@"fps"];
    [ud setBool:self.metalFxSwitch.isOn forKey:@"metalfx"];
    [ud setBool:self.fpsCounterSwitch.isOn forKey:@"fpscounter"];
    [ud setBool:self.metalHudSwitch.isOn forKey:@"metalhud"];
    // Ensure ScriptHookV stays enabled in Roleplay mode if user toggled it on
    [ud setBool:(mode == GTALaunchModeRoleplay ? YES : self.scriptHookSwitch.isOn) forKey:@"scripthook"];

    [ud setObject:(self.rpServerNameField.text ?: @"NEOCITY RP") forKey:@"custom_rp_name"];
    [ud setObject:(self.rpRelayField.text ?: @"") forKey:@"custom_rp_relay"];
    [ud setObject:(self.rpPasswordField.text ?: @"") forKey:@"custom_rp_password"];
    [ud setObject:(self.rpNuiUrlField.text ?: @"") forKey:@"custom_rp_nui_url"];
    [ud setObject:(self.rpCharacterField.text ?: @"Warga Baru") forKey:@"custom_rp_character"];
    [ud setBool:self.rpNuiOverlaySwitch.isOn forKey:@"custom_rp_nui_enabled"];

    [ud setObject:(self.serverField.text ?: @"") forKey:@"custom_online_server"];
    [ud setObject:(self.passwordField.text ?: @"") forKey:@"custom_online_password"];
    [ud synchronize];
}

#pragma mark - File Scanning & Importing

- (void)refreshGameFiles {
    [self.spinner startAnimating];
    self.statusBadge.text = @"Scanning Documents/GTAV...";
    self.statusBadge.textColor = [UIColor systemYellowColor];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        GTAGameScanResult *scan = GTAScanGameDirectory();
        dispatch_async(dispatch_get_main_queue(), ^{
            self.lastScan = scan;
            [self.spinner stopAnimating];
            self.fixMsaaButton.hidden = !scan.hasUnsafeMultisample;

            if (scan.hasCommonRpf) {
                self.statusBadge.text = [NSString stringWithFormat:@"READY (%@)", GTAFormatBytes(scan.totalBytes)];
                self.statusBadge.textColor = [UIColor systemGreenColor];
            } else {
                self.statusBadge.text = @"MISSING common.rpf";
                self.statusBadge.textColor = [UIColor systemRedColor];
            }

            self.filesDetailLabel.text = [NSString stringWithFormat:
                @"Path: Files > On My iPhone > GTA V > GTAV\n"
                @"common.rpf      : %@\n"
                @"x64a-w.rpf      : %ld / 23 found\n"
                @"update.rpf      : %@\n"
                @"update2.rpf     : %@\n"
                @"ScriptHook mods : %ld (.dll/.asi)\n"
                @"DLC/RPF mods    : %ld",
                scan.hasCommonRpf ? @"OK" : @"NOT FOUND",
                (long)scan.x64ArchiveCount,
                scan.hasUpdateRpf ? @"OK" : @"Missing",
                scan.hasUpdate2Rpf ? @"OK" : @"Missing",
                (long)scan.scriptModCount,
                (long)scan.dlcModCount
            ];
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
    [self.spinner startAnimating];
    self.statusBadge.text = @"Importing files...";
    self.statusBadge.textColor = [UIColor systemYellowColor];

    GTAPickerMode mode = self.pickerMode;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *gameDir = GTAGameDir();
        NSString *scriptsDir = [gameDir stringByAppendingPathComponent:@"scripts"];
        NSString *modsDir = [gameDir stringByAppendingPathComponent:@"mods"];
        [fm createDirectoryAtPath:gameDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:scriptsDir withIntermediateDirectories:YES attributes:nil error:nil];
        [fm createDirectoryAtPath:modsDir withIntermediateDirectories:YES attributes:nil error:nil];

        NSInteger imported = 0;
        NSString *lastErr = nil;

        for (NSURL *url in urls) {
            BOOL scoped = [url startAccessingSecurityScopedResource];
            BOOL isDir = NO;
            [fm fileExistsAtPath:url.path isDirectory:&isDir];
            NSError *err = nil;

            if (mode == GTAPickerModeGameFolder && isDir) {
                NSArray<NSString *> *children = [fm contentsOfDirectoryAtPath:url.path error:&err];
                for (NSString *child in children) {
                    NSString *src = [url.path stringByAppendingPathComponent:child];
                    NSString *dst = [gameDir stringByAppendingPathComponent:child];
                    if ([fm fileExistsAtPath:dst]) {
                        [fm removeItemAtPath:dst error:nil];
                    }
                    if ([fm copyItemAtPath:src toPath:dst error:&err]) {
                        imported++;
                    } else if (err) {
                        lastErr = err.localizedDescription;
                    }
                }
            } else {
                NSString *name = url.lastPathComponent;
                NSString *ext = name.pathExtension.lowercaseString;
                NSString *targetDir = gameDir;
                if (mode == GTAPickerModeModOrScript) {
                    if ([ext isEqualToString:@"dll"] || [ext isEqualToString:@"asi"]) {
                        targetDir = scriptsDir;
                    } else {
                        targetDir = modsDir;
                    }
                }
                NSString *dst = [targetDir stringByAppendingPathComponent:name];
                if ([fm fileExistsAtPath:dst]) {
                    [fm removeItemAtPath:dst error:nil];
                }
                if ([fm copyItemAtPath:url.path toPath:dst error:&err]) {
                    imported++;
                } else if (err) {
                    lastErr = err.localizedDescription;
                }
            }

            if (scoped) {
                [url stopAccessingSecurityScopedResource];
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshGameFiles];
            NSString *msg = lastErr
                ? [NSString stringWithFormat:@"Imported %ld item(s). Last error: %@", (long)imported, lastErr]
                : [NSString stringWithFormat:@"Successfully imported %ld item(s).", (long)imported];
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Import Complete"
                                                                           message:msg
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        });
    });
}

- (void)fixMsaaTapped {
    NSString *path = GTACommandlinePath();
    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!content) return;

    NSRegularExpression *rx = [NSRegularExpression regularExpressionWithPattern:@"-multiSample(\\s+\\d+)?"
                                                                        options:NSRegularExpressionCaseInsensitive
                                                                          error:nil];
    NSString *cleaned = [rx stringByReplacingMatchesInString:content
                                                     options:0
                                                       range:NSMakeRange(0, content.length)
                                                withTemplate:@""];
    [cleaned writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [self refreshGameFiles];
}

#pragma mark - Launch Engine + Optional FiveM NUI Overlay

- (void)playTapped {
    [self settingsChanged];

    if (self.lastScan && !self.lastScan.hasCommonRpf) {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"GTAV Game Files Not Found"
                             message:@"common.rpf was not found in Files > On My iPhone > GTA V > GTAV.\n\nCopy your downloaded GTAV folder there (or tap Import GTAV Folder), or launch anyway to inspect."
                      preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Launch Anyway" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            [self executeEngineBoot];
        }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    [self executeEngineBoot];
}

- (void)executeEngineBoot {
    GTALaunchMode mode = (GTALaunchMode)self.modeControl.selectedSegmentIndex;
    BOOL attachNui = (mode == GTALaunchModeRoleplay && self.rpNuiOverlaySwitch.isOn);
    UIWindow *targetWindow = self.hostVC.view.window ?: self.view.window;
    UIViewController *stockPresenter = self.presentingViewController;

    NSDictionary *rpConfig = @{
        @"serverName": self.rpServerNameField.text.length ? self.rpServerNameField.text : @"NEOCITY RP",
        @"relay": self.rpRelayField.text ?: @"",
        @"nuiUrl": self.rpNuiUrlField.text ?: @"",
        @"characterName": self.rpCharacterField.text.length ? self.rpCharacterField.text : @"Warga Baru",
        @"scriptMods": @(self.lastScan ? self.lastScan.scriptModCount : 0),
        @"x64Count": @(self.lastScan ? self.lastScan.x64ArchiveCount : 0)
    };

    GTAPlayBlock playBlock = self.onPlay;
    self.onPlay = nil;
    // Dismiss custom launcher AND the underlying stock MPLauncherViewController cleanly before calling onPlay()
    [self dismissViewControllerAnimated:NO completion:^{
        void (^finishBoot)(void) = ^{
            if (playBlock) {
                playBlock();
            }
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

- (void)openStockLauncherTapped {
    // Stock MPLauncherViewController is already safely underneath; simply dismiss our modal overlay
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)onQuit {
    [[GTARoleplayOverlayManager shared] detach];
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - Crash-Proof Runtime Hook Installation

static id CustomInitWithPlayHost(id self, SEL _cmd, GTAPlayBlock onPlay, UIViewController *host) {
    // Keep the genuine MPLauncherViewController instance intact so libgtacompat.dylib never crashes on ivars/selectors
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
    if (alreadyShown.boolValue) {
        return;
    }
    objc_setAssociatedObject(self, kGTACustomShownKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    GTAPlayBlock playBlock = objc_getAssociatedObject(self, kGTAPlayBlockKey);
    UIViewController *host = objc_getAssociatedObject(self, kGTAHostVCKey);
    if (!playBlock || ![self isKindOfClass:[UIViewController class]]) {
        return;
    }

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
    if (!launcherCls) {
        NSLog(@"[CustomLauncher] MPLauncherViewController not loaded yet.");
        return;
    }
    Method initM = class_getInstanceMethod(launcherCls, sel_registerName("initWithPlay:host:"));
    if (initM) {
        gOrigInitWithPlayHost = method_setImplementation(initM, (IMP)CustomInitWithPlayHost);
    }
    Method appearM = class_getInstanceMethod(launcherCls, sel_registerName("viewDidAppear:"));
    if (appearM) {
        gOrigViewDidAppear = method_setImplementation(appearM, (IMP)CustomLauncherViewDidAppear);
    } else {
        class_addMethod(launcherCls, sel_registerName("viewDidAppear:"), (IMP)CustomLauncherViewDidAppear, "v@:B");
    }
    NSLog(@"[CustomLauncher] Installed crash-proof hooks on MPLauncherViewController");
}
