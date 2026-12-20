//
//  ViewController.m
//  ClaudePatcher
//
//  Created by Efimov.mg on 23/2/2026.
//
#import <objc/runtime.h>
#import "ViewController.h"
#import "PolyfillsLoader.h"
#import "LoadingOverlayView.h"
#import "NativeTranspiler.h"
#import "NotificationBridge.h"
#import "TranspilerUpdater.h"
#import "TranspilerUpdateBanner.h"
#import "WebDownloads.h"

#import <WebKit/WebKit.h>
#import <os/proc.h>
#import <sys/utsname.h>

/// Where claude.ai's modules are served from; the transpiler resolves relative
/// imports against it. Must match BASE_URL in patch.js.
static NSString *const kModuleBaseURL = @"https://assets-proxy.anthropic.com/claude-ai/v2/assets/v1";

/// claude.ai's server answers iOS before 16.4 with a "This device's software is
/// out of date" page instead of the app, judging by the User-Agent alone. The
/// web view therefore introduces itself as Safari 16.4; what 16.4 has and the
/// real WebKit lacks is supplied by the transpiler (given the real version) and
/// the polyfills.
static NSString *const kSafari164UserAgent =
    @"Mozilla/5.0 (iPhone; CPU iPhone OS 16_4 like Mac OS X) AppleWebKit/605.1.15 "
     "(KHTML, like Gecko) Version/16.4 Mobile/15E148 Safari/604.1";

/// claude.ai still notices the older WebKit and shows "This device's software is
/// out of date" above the composer. Closing it stores this key in sessionStorage
/// (so it comes back in every new session); store it before the page starts.
static NSString *const kDismissOutdatedNoticeScript =
    @"try{sessionStorage.setItem('unsupported-browser-notice-dismissed','1')}catch(e){}";

/// Prefetching starts when the page reports it is ready, or this long after it
/// finished loading if no ready signal comes.
static const NSTimeInterval kPrefetchFallbackDelay = 15.0;

/// Number of modules the previous successful launch had to transpile — used to
/// turn the module counter into a real percentage on every launch but the first.
static NSString *const kModuleCountKey = @"LastModuleCount";

/// Seconds without any module activity before the page is assumed to be ready.
static const NSTimeInterval kSettleAfterReadySignal = 0.3;
static const NSTimeInterval kSettleWithoutReadySignal = 6.0;
/// Claude paints seconds after the last module runs — on claude.ai the first text
/// appears around 15s in, far later than module activity settles, and much later
/// still on an older device. So a JS error logged along the way must not be called
/// a failure until the app has really had time to show something.
/// A module that failed to execute never registered its exports, so everything
/// importing it stays blocked — once activity stops there is nothing left to wait
/// for, and no paint is coming.
static const NSTimeInterval kSettleAfterModuleFailure = 2.5;
static const NSTimeInterval kMinimumElapsedBeforeErrorScreen = 30.0;
/// Hard stop: never keep the overlay up longer than this.
static const NSTimeInterval kLoadingTimeout = 60.0;
/// Crash diagnostics: a page with no crash for this long after it finished
/// loading counts as surviving.
static const NSTimeInterval kDiagStableAfterFinish = 12.0;
static const NSTimeInterval kDiagStableAfterFinishLocal = 3.0;
/// A step that never finishes loading ends here.
static const NSTimeInterval kDiagStepTimeout = 45.0;
static NSString *const kLastDiagnosticsReportKey = @"LastDiagnosticsReport";
static NSString *const kClaudeURL = @"https://claude.ai";
/// A blank page loaded without network, to test WebKit and the injected scripts
/// on their own.
static NSString *const kDiagTestPage =
    @"<!DOCTYPE html><html><head><meta name=viewport content='width=device-width'></head>"
     "<body><p>IIIANCLI diagnostics test page</p></body></html>";

/// One page load of the crash diagnostics: which page, and what is injected.
@interface DiagStep : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) BOOL claudePage;   // NO: the local test page
@property (nonatomic, assign) BOOL transpiler;   // legacy-transpiler.js + patch.js
@property (nonatomic, copy, nullable) NSArray<PolyfillEntry *> *polyfills;
@property (nonatomic, assign) BOOL isBisect;
// Result
@property (nonatomic, assign) BOOL ended;
@property (nonatomic, assign) BOOL crashed;
@property (nonatomic, copy, nullable) NSString *outcome;
+ (instancetype)named:(NSString *)name
               claude:(BOOL)claude
           transpiler:(BOOL)transpiler
            polyfills:(nullable NSArray<PolyfillEntry *> *)polyfills;
@end

@implementation DiagStep
+ (instancetype)named:(NSString *)name
               claude:(BOOL)claude
           transpiler:(BOOL)transpiler
            polyfills:(nullable NSArray<PolyfillEntry *> *)polyfills {
    DiagStep *step = [[DiagStep alloc] init];
    step.name = name;
    step.claudePage = claude;
    step.transpiler = transpiler;
    step.polyfills = polyfills.count > 0 ? polyfills : nil;
    return step;
}
@end

/// Reports page milestones to the app as they happen, so the last ones before a
/// web process crash survive it. Plain ES5: it must run on any iOS version.
static NSString *const kTraceScript =
    @"(function(){"
     "var post=function(t){try{window.webkit.messageHandlers.loadingStatus.postMessage({stage:'trace',text:String(t).slice(0,140)})}catch(e){}};"
     "var short=function(u){u=String(u||'').split('?')[0];var p=u.split('/');return p[p.length-1]||u};"
     "post('document start '+location.pathname);"
     "document.addEventListener('readystatechange',function(){post('readyState '+document.readyState)});"
     "window.addEventListener('error',function(e){var t=e&&e.target;"
       "post(e&&e.message?'error '+e.message+(e.filename?' @'+short(e.filename)+':'+e.lineno:'')"
       ":'load error '+(t&&t.tagName||'')+' '+short(t&&(t.src||t.href)))},true);"
     "new MutationObserver(function(ms){for(var i=0;i<ms.length;i++){var n=ms[i].addedNodes;"
       "for(var j=0;j<n.length;j++){var x=n[j];"
         "if(x.tagName==='SCRIPT'){post('script '+(x.src?short(x.src):'inline '+(x.textContent||'').length+'B')+(x.type?' ['+x.type+']':''))}"
         "else if(x.tagName==='LINK'&&x.rel&&x.rel!=='stylesheet'&&x.rel!=='icon'){post('link '+x.rel+' '+short(x.href))}"
       "}}}).observe(document.documentElement||document,{childList:true,subtree:true});"
    "})();";

/// WebKit before iOS 17 crashes laying out CSS subgrid nested in a grid through a
/// flex item (WebCore::GridIterator::nextGridItem, EXC_BREAKPOINT). claude.ai's
/// login page does exactly that (`li.grid-cols-subgrid` in its pricing list), so
/// the web process died on the first layout, before any script ran.
/// A subgrid takes its tracks and gaps from its parent; `inherit` copies the
/// parent's track list, which is the same layout when the subgrid spans all of
/// the parent's tracks. The style is put back if the page removes it.
static NSString *const kSubgridFixScript =
    @"(function(){"
     "var id='iiiancli-subgrid-fix';"
     "var css='[class*=\"grid-cols-subgrid\"],[class*=\"grid-template-columns:subgrid\"]{grid-template-columns:inherit!important}'"
       "+'[class*=\"grid-rows-subgrid\"],[class*=\"grid-template-rows:subgrid\"]{grid-template-rows:inherit!important}'"
       "+':where([class*=\"grid-cols-subgrid\"],[class*=\"grid-template-columns:subgrid\"]){column-gap:inherit}'"
       "+':where([class*=\"grid-rows-subgrid\"],[class*=\"grid-template-rows:subgrid\"]){row-gap:inherit}';"
     "var add=function(){if(document.getElementById(id))return;"
       "var s=document.createElement('style');s.id=id;s.textContent=css;"
       "(document.head||document.documentElement).appendChild(s)};"
     "add();"
     "new MutationObserver(function(){if(!document.getElementById(id))add()})"
       ".observe(document.documentElement||document,{childList:true,subtree:true});"
    "})();";

/// The Popover polyfill puts its stand-in for the browser's popover defaults
/// (a medium solid border, padding, Canvas background) in `@layer popover-polyfill`,
/// declared after the site's layers, so it beats the site's own reset and the empty
/// toast region shows as a black bar above the composer whenever it opens. Declaring
/// that layer first makes it the weakest, where real browser defaults sit.
static NSString *const kPopoverLayerOrderScript =
    @"(function(){"
     "var id='iiiancli-layer-order';"
     "var add=function(){if(document.getElementById(id))return;"
       "var r=document.documentElement;if(!r)return;"
       "var s=document.createElement('style');s.id=id;s.textContent='@layer popover-polyfill;';"
       "r.insertBefore(s,r.firstChild)};"
     "add();"
     "new MutationObserver(function(){if(!document.getElementById(id))add()})"
       ".observe(document.documentElement||document,{childList:true,subtree:true});"
    "})();";

/// Whether claude.ai's React app took over the page. The server-rendered HTML
/// already shows text ("로딩 중..."), so a painted page proves nothing: when the
/// app's modules fail, React never mounts on #root. 'ok' = mounted, 'stuck' =
/// claude.ai's shell without the app, 'other' = some other page (a Cloudflare
/// check, an error page) that must not be called a failure.
static NSString *const kAppMountedScript =
    @"(function(){var r=document.getElementById('root');"
     "var n=[document.documentElement,document.body,r].concat(document.body?[].slice.call(document.body.children):[]);"
     "for(var i=0;i<n.length;i++){var e=n[i];if(!e)continue;var k=Object.keys(e);"
     "for(var j=0;j<k.length;j++){if(k[j].indexOf('__reactContainer$')===0||k[j].indexOf('__reactFiber$')===0)return 'ok';}}"
     "return r?'stuck':'other';})()";

/// First look after the page finished loading; claude.ai mounts within a few
/// seconds when its modules come from the cache.
static const NSTimeInterval kMountFirstCheck = 15.0;
static const NSTimeInterval kMountRecheck = 3.0;
/// Module work must have been quiet (and the app in front) this long before a
/// page that has not mounted counts as failed...
static const NSTimeInterval kMountQuietBeforeVerdict = 8.0;
/// ...unless loading has gone on this long regardless.
static const NSTimeInterval kMountGiveUp = 90.0;
/// While the update banner is up, look this often so it can say "done" promptly.
static const NSTimeInterval kMountCheckWhileUpdating = 1.0;
/// Share of the banner's bar for the download; the reload fills the rest.
static const float kBannerDownloadShare = 0.3f;

/// Most recent page events kept for the crash screen.
static const NSUInteger kMaxTraceEntries = 40;
static const NSUInteger kTraceEntriesShown = 8;

@interface ViewController () <WKNavigationDelegate, WKScriptMessageHandler>

@property (nonatomic) IBOutlet WKWebView *webView;

@property (nonatomic, strong) LoadingOverlayView *loadingOverlay;
@property (nonatomic, strong) NSTimer *settleTimer;
@property (nonatomic, strong) NSDate *lastActivity;
@property (nonatomic, strong) NSDate *loadingStartedAt;
@property (nonatomic, assign) NSInteger modulesDone;
@property (nonatomic, assign) NSInteger modulesExpected;
@property (nonatomic, assign) NSInteger pendingScripts;
@property (nonatomic, assign) BOOL pageReady;
@property (nonatomic, assign) BOOL navigationFinished;
@property (nonatomic, copy, nullable) NSString *lastErrorMessage;
@property (nonatomic, copy, nullable) NSString *moduleFailure;
@property (nonatomic, assign) NSInteger errorCount;
@property (nonatomic, copy, nullable) NSString *siteBuild;
@property (nonatomic, assign) BOOL showingFailure;
/// Web process terminations since the page last became ready.
@property (nonatomic, assign) NSInteger consecutiveCrashes;

@property (nonatomic, strong) NativeTranspiler *nativeTranspiler;
/// Bumped for every new page, so results meant for a page that is gone are dropped.
@property (nonatomic, assign) NSInteger pageGeneration;
@property (nonatomic, assign) NSInteger pendingTranspiles;
@property (nonatomic, assign) NSInteger modulesRequested;
@property (nonatomic, assign) NSInteger modulesFromCache;
@property (nonatomic, assign) NSInteger modulesCompiled;
@property (nonatomic, assign) NSInteger modulesEvaluated;
@property (nonatomic, copy, nullable) NSString *currentModule;
@property (nonatomic, assign) NSInteger pageErrors;
/// Page events of the current page load, oldest first.
@property (nonatomic, strong) NSMutableArray<NSString *> *pageTrace;

// Crash diagnostics
@property (nonatomic, assign) BOOL diagnosticsRunning;
@property (nonatomic, strong) NSMutableArray<DiagStep *> *diagQueue;
@property (nonatomic, strong) NSMutableArray<DiagStep *> *diagDone;
@property (nonatomic, strong, nullable) DiagStep *diagCurrent;
@property (nonatomic, strong, nullable) NSDate *diagStepStartedAt;
@property (nonatomic, strong, nullable) NSDate *diagPageFinishedAt;
@property (nonatomic, strong, nullable) NSTimer *diagTimer;
@property (nonatomic, copy, nullable) NSString *diagTrigger;
/// Polyfill bisection: the entries still suspected, and the setup they are tested in.
@property (nonatomic, copy, nullable) NSArray<PolyfillEntry *> *bisectSuspects;
@property (nonatomic, copy, nullable) NSArray<PolyfillEntry *> *bisectTesting;
@property (nonatomic, assign) BOOL bisectWithTranspiler;
@property (nonatomic, copy, nullable) NSString *bisectResult;

// Transpiler updates from GitHub, and the "not supported yet" alert
/// claude.ai's app mounted on the current page.
@property (nonatomic, assign) BOOL appMounted;
@property (nonatomic, strong, nullable) NSDate *pageStartedAt;
@property (nonatomic, strong, nullable) NSDate *becameActiveAt;
/// The first error the current page reported, shown in the alert.
@property (nonatomic, copy, nullable) NSString *firstPageError;
@property (nonatomic, assign) BOOL handlingUnmountedPage;
/// Progress card for a transpiler download and the reload that applies it.
@property (nonatomic, strong, nullable) TranspilerUpdateBanner *updateBanner;
@property (nonatomic, strong, nullable) NSTimer *bannerTimer;
@property (nonatomic, strong, nullable) NSProgress *bannerDownload;
/// The page is reloading with a newer transpiler; done once the app mounts.
@property (nonatomic, assign) BOOL applyingUpdate;

/// Files the page downloads (iOS 14.5 and later): a WebDownloads.
@property (nonatomic, strong, nullable) id webDownloads;

@end

@implementation ViewController

/// Injects a bundled .js file as a document-start user script, in the order added.
- (void)injectScriptNamed:(NSString *)name {
    NSURL *scriptURL = [NSBundle.mainBundle URLForResource:name withExtension:@"js"];
    NSString *js = scriptURL
        ? [NSString stringWithContentsOfURL:scriptURL encoding:NSUTF8StringEncoding error:nil]
        : nil;
    if (js.length == 0) {
        NSLog(@"[inject] %@.js is missing from the bundle", name);
        return;
    }

    WKUserScript *userScript = [[WKUserScript alloc] initWithSource:js
                                                     injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                  forMainFrameOnly:YES];
    [_webView.configuration.userContentController addUserScript:userScript];
}

/// legacy-transpiler.js as the updater has it: a verified download from GitHub,
/// or the bundled copy.
- (void)injectTranspiler {
    NSString *js = [TranspilerUpdater shared].currentSource;
    if (js.length == 0) {
        NSLog(@"[inject] no legacy-transpiler.js");
        return;
    }
    [_webView.configuration.userContentController addUserScript:
        [[WKUserScript alloc] initWithSource:js
                               injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                            forMainFrameOnly:YES]];
}

- (void)injectIOSVersion {
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    NSString *versionString = [NSString stringWithFormat:@"%ld.%ld",
                               (long)version.majorVersion,
                               (long)version.minorVersion];
    
    NSString *js = [NSString stringWithFormat:
                    @"window.iosVersion = %@;",
                    [self jsStringLiteral:versionString]];
    
    WKUserScript *script = [[WKUserScript alloc] initWithSource:js
                                                  injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                               forMainFrameOnly:YES];
    [_webView.configuration.userContentController addUserScript:script];
}

- (void)injectCustomCSS {
    NSString *css = @"button[data-testid='login-with-google'] { display: none !important; }"
    "button[data-testid='login-with-google'] + p { display: none !important; }"
    ".dframe-root[data-variant='web'][data-collapsed][data-hovering]:not([data-wco]) .dframe-sidebar-body { opacity: 1 !important; }";
    NSString *js = [NSString stringWithFormat:
                    @"(function(){"
                    "var s=document.createElement('style');"
                    "s.textContent=%@;"
                    "document.head.appendChild(s);"
                    "})()", [self jsStringLiteral:css]];
    WKUserScript *script = [[WKUserScript alloc] initWithSource:js
                                                  injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                               forMainFrameOnly:YES];
    [_webView.configuration.userContentController addUserScript:script];
}

- (NSString *)jsStringLiteral:(NSString *)str {
    NSString *escaped = [str stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    return [NSString stringWithFormat:@"'%@'", escaped];
}

- (void)viewDidLoad {
    [super viewDidLoad];

    self.view.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return tc.userInterfaceStyle == UIUserInterfaceStyleDark
        ? [UIColor colorWithRed:31/255.0 green:31/255.0 blue:30/255.0 alpha:1.0]   // #1f1f1e
        : [UIColor colorWithRed:0xF8/255.0 green:0xF7/255.0 blue:0xF3/255.0 alpha:1.0];  // #F8F7F3
    }];

    UIRefreshControl *refreshControl = [[UIRefreshControl alloc] init];
    [refreshControl addTarget:self action:@selector(handleRefresh:) forControlEvents:UIControlEventValueChanged];
    _webView.scrollView.refreshControl = refreshControl;

    _webView.opaque = NO;
    _webView.backgroundColor = UIColor.clearColor;
    _webView.navigationDelegate = self;
    _webView.scrollView.scrollEnabled = YES;
    if (@available(iOS 14.5, *)) {
        self.webDownloads = [[WebDownloads alloc] initWithPresenter:self];
    }

    [self.webView.configuration.userContentController addScriptMessageHandler:self name:@"patchScript"];
    [self.webView.configuration.userContentController addScriptMessageHandler:self name:@"loadingStatus"];
    [self.webView.configuration.userContentController addScriptMessageHandler:self name:@"moduleLoader"];
    [[NotificationBridge shared] attachToWebView:_webView];

    NSOperatingSystemVersion os = [[NSProcessInfo processInfo] operatingSystemVersion];
    NSString *osVersion = [NSString stringWithFormat:@"%ld.%ld", (long)os.majorVersion, (long)os.minorVersion];
    self.nativeTranspiler = [[NativeTranspiler alloc] initWithBaseURL:kModuleBaseURL iOSVersion:osVersion];
    [self.nativeTranspiler attachWebWorkersToView:self.view];

    if (os.majorVersion < 16 || (os.majorVersion == 16 && os.minorVersion < 4)) {
        _webView.customUserAgent = kSafari164UserAgent;
    }

    [self.webView addObserver:self forKeyPath:@"estimatedProgress" options:0 context:NULL];

    self.becameActiveAt = [NSDate date];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(appDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];
    __weak typeof(self) weakSelf = self;
    [TranspilerUpdater shared].downloadStarted = ^(NSInteger from, NSInteger to, NSProgress *progress) {
        [weakSelf showDownloadBannerFrom:from to:to progress:progress];
    };
    // A newer transpiler on GitHub is used right away unless the page is
    // already up and working; then it waits for the next launch.
    [[TranspilerUpdater shared] checkForUpdate:^(TranspilerUpdateResult result, NSString *detail) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        if (result != TranspilerUpdateResultUpdated) {
            [strongSelf hideUpdateBanner];
        } else if (!strongSelf.appMounted && !strongSelf.diagnosticsRunning) {
            [strongSelf applyTranspilerUpdate];
        } else {
            [strongSelf stopBannerTimer];
            [strongSelf.updateBanner finishWithTitle:@"다음 실행 때 적용돼요"
                                              detail:[NSString stringWithFormat:@"r%ld",
                                                      (long)[TranspilerUpdater shared].currentRevision]];
            strongSelf.updateBanner = nil;
        }
    }];

    //[self showLoadingOverlay];

    // Injecting the polyfills reads a few hundred files off disk, so give the
    // overlay a chance to reach the screen before blocking the main thread.
    dispatch_async(dispatch_get_main_queue(), ^{
        [self startLoading];
    });
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_bannerTimer invalidate];
    [_settleTimer invalidate];
    [_webView removeObserver:self forKeyPath:@"estimatedProgress"];
}

/// (Re)installs the user scripts; takes effect on the next navigation. The trace
/// script always goes first.
- (void)installUserScriptsWithTranspiler:(BOOL)transpiler
                               polyfills:(nullable NSArray<PolyfillEntry *> *)polyfills {
    WKUserContentController *controller = _webView.configuration.userContentController;
    [controller removeAllUserScripts];

    [controller addUserScript:[[WKUserScript alloc] initWithSource:kTraceScript
                                                     injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                  forMainFrameOnly:YES]];
    if ([[NSProcessInfo processInfo] operatingSystemVersion].majorVersion < 17) {
        [controller addUserScript:[[WKUserScript alloc] initWithSource:kSubgridFixScript
                                                         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                      forMainFrameOnly:NO]];
        [controller addUserScript:[[WKUserScript alloc] initWithSource:kPopoverLayerOrderScript
                                                         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                      forMainFrameOnly:NO]];
    }
    if (_webView.customUserAgent.length > 0) {
        [controller addUserScript:[[WKUserScript alloc] initWithSource:kDismissOutdatedNoticeScript
                                                         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                      forMainFrameOnly:YES]];
    }
    // Before the transpiler, which locks window.fetch: notifications.js watches
    // replies through it.
    [controller addUserScript:[[NotificationBridge shared] permissionUserScript]];
    [self injectScriptNamed:@"notifications"];
    [self injectIOSVersion];
    [self injectCustomCSS];
    if (transpiler) {
        [self injectTranspiler];
        [self injectScriptNamed:@"patch"];
    }
    if (polyfills.count > 0) {
        [PolyfillsLoader injectEntries:polyfills intoController:controller];
    }
}

- (void)installNormalUserScripts {
    [self installUserScriptsWithTranspiler:YES polyfills:[PolyfillsLoader entries]];
}

- (void)addTrace:(NSString *)text {
    if (text.length == 0) {
        return;
    }
    if (self.pageTrace == nil) {
        self.pageTrace = [NSMutableArray array];
    }
    [self.pageTrace addObject:text];
    if (self.pageTrace.count > kMaxTraceEntries) {
        [self.pageTrace removeObjectAtIndex:0];
    }
}

- (NSString *)lastTraces:(NSUInteger)count {
    NSUInteger n = MIN(count, self.pageTrace.count);
    if (n == 0) {
        return @"(no page events)";
    }
    NSArray *tail = [self.pageTrace subarrayWithRange:NSMakeRange(self.pageTrace.count - n, n)];
    return [tail componentsJoinedByString:@" > "];
}

- (void)startLoading {
    [self.loadingOverlay setStage:@"Preparing compatibility layer" detail:nil];

    [self installNormalUserScripts];

    [self.loadingOverlay setProgress:0.05 animated:YES];
    [self.loadingOverlay setStage:@"Connecting to claude.ai" detail:nil];

    [_webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"https://claude.ai"]]];
//    [_webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"http://192.168.1.136:3000"]]];
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleDefault;
}

- (void)handleRefresh:(UIRefreshControl *)refreshControl {
    [_webView reload];
}

#pragma mark - Loading overlay

- (void)showLoadingOverlay {
    if (self.loadingOverlay.superview != nil) {
        return;
    }

    LoadingOverlayView *overlay = [[LoadingOverlayView alloc] initWithFrame:self.view.bounds];
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:overlay];
    self.loadingOverlay = overlay;

    [overlay setStage:@"Starting" detail:nil];

    self.modulesExpected = [[NSUserDefaults standardUserDefaults] integerForKey:kModuleCountKey];
    [self resetLoadingProgress];
}

- (void)resetLoadingProgress {
    self.modulesDone = 0;
    self.pendingScripts = 0;
    self.pageReady = NO;
    self.navigationFinished = NO;
    self.showingFailure = NO;
    self.moduleFailure = nil;
    self.lastActivity = [NSDate date];
    self.loadingStartedAt = [NSDate date];

    [self.settleTimer invalidate];
    self.settleTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                        target:self
                                                      selector:@selector(checkIfSettled)
                                                      userInfo:nil
                                                       repeats:YES];
}

- (BOOL)isLoadingOverlayVisible {
    return self.loadingOverlay.superview != nil;
}

- (void)noteActivity {
    self.lastActivity = [NSDate date];
}

/// Dismisses the overlay once module activity has stopped, or after a hard timeout.
- (void)checkIfSettled {
    if (![self isLoadingOverlayVisible]) {
        [self.settleTimer invalidate];
        self.settleTimer = nil;
        return;
    }
    if (self.diagnosticsRunning) {
        return;
    }

    NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:self.loadingStartedAt];

    // Compiling a big chunk natively can outlast the timeout on an old device;
    // it always ends in a result or an error, so wait for it.
    if (elapsed > kLoadingTimeout && self.pendingTranspiles == 0) {
        NSLog(@"[loading] timed out after %.0fs", kLoadingTimeout);
        // Out of time. If application code did run, the app is most likely just slow
        // — show it rather than accusing it of failing.
        if (self.pageReady || self.modulesDone > 0) {
            [self finishLoading];
        } else {
            [self showFailure:@"Claude is taking longer than expected to load."
                      details:[self errorDetails]];
        }
        return;
    }

    if (self.pendingScripts > 0 || self.pendingTranspiles > 0) {
        return;
    }

    NSTimeInterval idle = [[NSDate date] timeIntervalSinceDate:self.lastActivity];
    if (self.pageReady) {
        if (idle >= kSettleAfterReadySignal) {
            [self finishLoading];
        }
        return;
    }

    // No ready signal from the page: wait until the navigation itself finished
    // and nothing has been transpiled for a while, then decide whether the page
    // simply had nothing to transpile or actually failed.
    if (!self.navigationFinished) {
        return;
    }

    // A module failed to execute, so the import graph is stuck: waiting for a paint
    // that cannot happen only delays telling the user. A late "ready" still cancels
    // this, see -handleLoadingStatus:.
    if (self.moduleFailure != nil && idle >= kSettleAfterModuleFailure) {
        [self showFailure:@"Claude could not be started on this iOS version."
                  details:[self errorDetails]];
        return;
    }

    if (idle < kSettleWithoutReadySignal) {
        return;
    }

    if (self.modulesDone == 0) {
        [self showFailure:@"The page loaded but no application code was executed."
                  details:@"No script was intercepted by the transpiler."];
        return;
    }

    if (self.lastErrorMessage != nil) {
        // Modules ran but nothing is on screen yet. Errors are common on the way up
        // and harmless — only conclude failure once the app has had long enough to
        // paint, and let a late "ready" cancel it (see -handleLoadingStatus:).
        if (elapsed >= kMinimumElapsedBeforeErrorScreen) {
            [self showFailure:@"Claude could not be started on this iOS version."
                      details:[self errorDetails]];
        }
        return;
    }

    [self finishLoading];
}

- (void)finishLoading {
    if (self.diagnosticsRunning) {
        return;
    }
    [self.settleTimer invalidate];
    self.settleTimer = nil;

    if (self.modulesDone > 0) {
        [[NSUserDefaults standardUserDefaults] setInteger:self.modulesDone forKey:kModuleCountKey];
    }

    [self.loadingOverlay setStage:@"Ready" detail:nil];
    [self.loadingOverlay setProgress:1.0 animated:YES];
    [self.loadingOverlay dismiss];
}

- (void)updateModuleProgress {
    if (![self isLoadingOverlayVisible]) {
        return;
    }

    float progress;
    if (self.modulesExpected > 0) {
        float ratio = MIN(1.0f, (float)self.modulesDone / (float)self.modulesExpected);
        progress = 0.28f + 0.67f * ratio;
    } else {
        // First launch: no estimate of the module count, approach 0.88 asymptotically.
        progress = 0.28f + 0.6f * (1.0f - expf(-(float)self.modulesDone / 30.0f));
    }
    [self.loadingOverlay setProgress:progress animated:YES];
}

- (NSString *)moduleStageText {
    if (self.modulesExpected > 0) {
        return [NSString stringWithFormat:@"Compiling modules · %ld/%ld",
                (long)MIN(self.modulesDone, self.modulesExpected), (long)self.modulesExpected];
    }
    if (self.modulesDone > 0) {
        return [NSString stringWithFormat:@"Compiling modules · %ld", (long)self.modulesDone];
    }
    return @"Compiling modules";
}

/// Turns the overlay into an error screen. Keeps the overlay up on purpose: a
/// failed load leaves a blank web view behind, which tells the user nothing.
- (void)showFailure:(NSString *)message details:(NSString *)details {
    if (![self isLoadingOverlayVisible] || self.diagnosticsRunning) {
        return;
    }

    NSLog(@"[loading] failed: %@ (%@)", message, details);

    self.showingFailure = YES;
    [self.settleTimer invalidate];
    self.settleTimer = nil;

    __weak typeof(self) weakSelf = self;
    [self.loadingOverlay showErrorWithMessage:message details:details retryHandler:^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        [strongSelf.loadingOverlay resetToLoading];
        [strongSelf.loadingOverlay setStage:@"Connecting to claude.ai" detail:nil];
        strongSelf.consecutiveCrashes = 0;
        strongSelf.lastErrorMessage = nil;
        [strongSelf resetLoadingProgress];
        [strongSelf reloadClaudeAfterFailure];
    } continueHandler:^{
        typeof(self) strongSelf = weakSelf;
        if ([strongSelf showingDiagnosticsPage]) {
            // Nothing to continue to on the parked page: load Claude behind the overlay.
            [strongSelf reloadClaudeAfterFailure];
        }
        [strongSelf.loadingOverlay dismiss];
    }];
}

- (void)showFailureForError:(NSError *)error {
    NSString *details = error.userInfo[@"WKJavaScriptExceptionMessage"] ?: error.localizedDescription;
    [self showFailure:@"Could not load claude.ai." details:details];
}

/// claude.ai ships no version number, and its entry chunk is served as
/// `index-<hash>.js` with the hash changing on every deploy — so that hash is the
/// closest thing to a build identifier. The module file names already reach us
/// through the loading messages, so it is picked out of those.
- (void)noteSiteBuildFromFile:(NSString *)file {
    if (![file isKindOfClass:NSString.class] ||
        ![file hasPrefix:@"index-"] || ![file hasSuffix:@".js"]) {
        return;
    }

    NSUInteger prefix = @"index-".length;
    NSUInteger suffix = @".js".length;
    if (file.length <= prefix + suffix) {
        return;
    }

    NSString *build = [file substringWithRange:NSMakeRange(prefix, file.length - prefix - suffix)];
    if (build.length == 0 || [build isEqualToString:self.siteBuild]) {
        return;
    }

    self.siteBuild = build;
    [self.loadingOverlay setSiteBuild:build];
    NSLog(@"[loading] claude.ai build %@", build);
}

/// Remembers the first failure seen while loading; -checkIfSettled decides
/// whether it actually kept the page from starting.
- (void)recordErrorMessage:(NSString *)message {
    [self notePageError:message];
    if (message.length == 0 || self.pageReady) {
        return;
    }
    NSLog(@"[loading] error while loading: %@", message);
    self.errorCount += 1;
    if (self.lastErrorMessage == nil) {
        self.lastErrorMessage = message;
    }
}

/// First error plus how many followed it — the rest are usually the same cause.
- (NSString *)errorDetails {
    if (self.lastErrorMessage == nil) {
        return nil;
    }
    if (self.errorCount > 1) {
        return [NSString stringWithFormat:@"%@\n\n+ %ld more error(s)",
                self.lastErrorMessage, (long)(self.errorCount - 1)];
    }
    return self.lastErrorMessage;
}

#pragma mark - KVO

- (void)observeValueForKeyPath:(NSString *)keyPath
                     ofObject:(id)object
                       change:(NSDictionary *)change
                      context:(void *)context {
    if (![keyPath isEqualToString:@"estimatedProgress"]) {
        return;
    }
    if (![self isLoadingOverlayVisible] || self.modulesDone > 0) {
        return;
    }
    // The page fetch itself only accounts for the first quarter of the bar.
    [self.loadingOverlay setProgress:0.05f + 0.20f * self.webView.estimatedProgress animated:YES];
}

#pragma mark - WKNavigationDelegate

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    if (@available(iOS 14.5, *)) {
        if (self.webDownloads != nil && [WebDownloads shouldDownloadAction:navigationAction onPage:webView.URL]) {
            decisionHandler(WKNavigationActionPolicyDownload);
            return;
        }
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView
    decidePolicyForNavigationResponse:(WKNavigationResponse *)navigationResponse
                      decisionHandler:(void (^)(WKNavigationResponsePolicy))decisionHandler {
    if (@available(iOS 14.5, *)) {
        if (self.webDownloads != nil && [WebDownloads shouldDownloadResponse:navigationResponse onPage:webView.URL]) {
            decisionHandler(WKNavigationResponsePolicyDownload);
            return;
        }
    }
    decisionHandler(WKNavigationResponsePolicyAllow);
}

- (void)webView:(WKWebView *)webView
    navigationAction:(WKNavigationAction *)navigationAction
   didBecomeDownload:(WKDownload *)download API_AVAILABLE(ios(14.5)) {
    [(WebDownloads *)self.webDownloads track:download];
}

- (void)webView:(WKWebView *)webView
    navigationResponse:(WKNavigationResponse *)navigationResponse
     didBecomeDownload:(WKDownload *)download API_AVAILABLE(ios(14.5)) {
    [(WebDownloads *)self.webDownloads track:download];
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
    [self beginPageGeneration];
    [self addTrace:[NSString stringWithFormat:@"navigate %@%@", webView.URL.host ?: @"", webView.URL.path ?: @""]];
    if ([self isLoadingOverlayVisible] && !self.diagnosticsRunning) {
        [self.loadingOverlay setStage:@"Connecting to claude.ai" detail:webView.URL.host];
        [self noteActivity];
    }
}

- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
    [self addTrace:[NSString stringWithFormat:@"commit %@", webView.URL.path ?: @""]];
    if ([self isLoadingOverlayVisible] && self.modulesDone == 0 && !self.diagnosticsRunning) {
        [self.loadingOverlay setStage:@"Loading page" detail:webView.URL.path];
        [self noteActivity];
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [webView.scrollView.refreshControl endRefreshing];
    if (!self.diagnosticsRunning) {
        [[NotificationBridge shared] pageDidFinishLoading];
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kPrefetchFallbackDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf.nativeTranspiler startPrefetching];
        });
    }
    [self addTrace:@"navigation finished"];

    if (self.diagnosticsRunning) {
        if (self.diagCurrent != nil && self.diagPageFinishedAt == nil) {
            self.diagPageFinishedAt = [NSDate date];
        }
        return;
    }

    self.navigationFinished = YES;
    [self scheduleMountCheckAfter:self.applyingUpdate ? kMountCheckWhileUpdating : kMountFirstCheck];
    if ([self isLoadingOverlayVisible] && self.modulesDone == 0) {
        [self.loadingOverlay setStage:@"Starting Claude" detail:nil];
        [self.loadingOverlay setProgress:0.28 animated:YES];
    }
}

- (void)handleNavigationError:(NSError *)error {
    if (error.code == NSURLErrorCancelled) {
        return;
    }
    [self addTrace:[NSString stringWithFormat:@"load failed: %@", error.localizedDescription]];
    if (self.diagnosticsRunning) {
        [self endDiagStepCrashed:NO
                         outcome:[NSString stringWithFormat:@"load failed: %@", error.localizedDescription]];
        return;
    }
    [self showFailureForError:error];
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [webView.scrollView.refreshControl endRefreshing];
    [self handleNavigationError:error];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    [webView.scrollView.refreshControl endRefreshing];
    [self handleNavigationError:error];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    [webView.scrollView.refreshControl endRefreshing];
    self.consecutiveCrashes += 1;
    NSString *where = [NSString stringWithFormat:@"modules %ld requested/%ld run · last: %@",
                       (long)self.modulesRequested, (long)self.modulesEvaluated,
                       [self lastTraces:kTraceEntriesShown]];
    NSLog(@"[loading] web process terminated: %@\n%@", where, [self moduleDiagnostics]);

    if (self.diagnosticsRunning) {
        [self endDiagStepCrashed:YES
                         outcome:[NSString stringWithFormat:@"CRASH · last: %@", [self lastTraces:3]]];
        return;
    }

    [self beginPageGeneration];
    if ([self showingDiagnosticsPage]) {
        // The parked blank page behind the report: nothing to diagnose.
        return;
    }
    [self startDiagnosticsAfterCrash:where];
}

#pragma mark - Crash diagnostics

/// Runs every test page load in one go after the web process crashes, then shows
/// a single report: whether WebKit, claude.ai itself or one of the injected
/// scripts is to blame, down to the single polyfill file when it is one of them.
- (void)startDiagnosticsAfterCrash:(NSString *)where {
    NSArray<PolyfillEntry *> *all = [PolyfillsLoader entries];
    self.diagnosticsRunning = YES;
    self.diagTrigger = where;
    self.diagDone = [NSMutableArray array];
    self.bisectSuspects = nil;
    self.bisectTesting = nil;
    self.bisectResult = nil;
    // The verdict reads these by position: keep the order.
    self.diagQueue = [@[
        [DiagStep named:@"test page, grid fix only" claude:NO transpiler:NO polyfills:nil],
        [DiagStep named:@"test page, all scripts" claude:NO transpiler:YES polyfills:all],
        [DiagStep named:@"claude.ai, grid fix only" claude:YES transpiler:NO polyfills:nil],
        [DiagStep named:@"claude.ai, polyfills only" claude:YES transpiler:NO polyfills:all],
        [DiagStep named:@"claude.ai, transpiler only" claude:YES transpiler:YES polyfills:nil],
        [DiagStep named:@"claude.ai, all scripts" claude:YES transpiler:YES polyfills:all],
    ] mutableCopy];

    [self showLoadingOverlay];
    if (self.showingFailure) {
        [self.loadingOverlay resetToLoading];
        self.showingFailure = NO;
    }
    [self.settleTimer invalidate];
    self.settleTimer = nil;

    [self.diagTimer invalidate];
    self.diagTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                      target:self
                                                    selector:@selector(diagTick)
                                                    userInfo:nil
                                                     repeats:YES];
    [self scheduleNextDiagStep];
}

- (void)scheduleNextDiagStep {
    self.diagCurrent = nil;
    // Give a crashed web process a moment to be cleaned up before the next load.
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf runNextDiagStep];
    });
}

- (void)runNextDiagStep {
    if (!self.diagnosticsRunning) {
        return;
    }
    if (self.diagQueue.count == 0) {
        [self planBisectStep];
    }
    DiagStep *step = self.diagQueue.firstObject;
    if (step == nil) {
        [self finishDiagnostics];
        return;
    }
    [self.diagQueue removeObjectAtIndex:0];
    self.diagCurrent = step;
    self.diagStepStartedAt = [NSDate date];
    self.diagPageFinishedAt = nil;

    [self.loadingOverlay setStage:[NSString stringWithFormat:@"Running diagnostics · step %ld",
                                   (long)self.diagDone.count + 1]
                           detail:step.name];

    [self installUserScriptsWithTranspiler:step.transpiler polyfills:step.polyfills];
    if (step.claudePage) {
        [self.webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:kClaudeURL]]];
    } else {
        [self.webView loadHTMLString:kDiagTestPage
                             baseURL:[NSURL URLWithString:@"https://claude.ai/iiiancli-diagnostics"]];
    }
}

- (void)diagTick {
    DiagStep *step = self.diagCurrent;
    if (!self.diagnosticsRunning || step == nil || step.ended) {
        return;
    }
    NSDate *now = [NSDate date];
    NSTimeInterval stable = step.claudePage ? kDiagStableAfterFinish : kDiagStableAfterFinishLocal;
    if (self.diagPageFinishedAt != nil && [now timeIntervalSinceDate:self.diagPageFinishedAt] >= stable) {
        [self endDiagStepCrashed:NO outcome:@"ok"];
    } else if ([now timeIntervalSinceDate:self.diagStepStartedAt] >= kDiagStepTimeout) {
        [self endDiagStepCrashed:NO outcome:@"ok, still loading at 45s"];
    }
}

- (void)endDiagStepCrashed:(BOOL)crashed outcome:(NSString *)outcome {
    DiagStep *step = self.diagCurrent;
    if (!self.diagnosticsRunning || step == nil || step.ended) {
        return;
    }
    step.ended = YES;
    step.crashed = crashed;

    NSMutableString *text = [outcome mutableCopy];
    if (self.pageErrors > 0) {
        [text appendFormat:@" · %ld JS errors", (long)self.pageErrors];
    }
    if (step.transpiler && step.claudePage) {
        [text appendFormat:@" · %ld modules run", (long)self.modulesEvaluated];
    }
    step.outcome = text;
    [self.diagDone addObject:step];
    NSLog(@"[diagnostics] %@: %@", step.name, text);

    if (step.isBisect) {
        [self bisectStepEnded:step];
    }
    [self scheduleNextDiagStep];
}

/// After the fixed steps: if the polyfills are to blame, halve the suspects until
/// one file is left, then load that one alone to confirm it.
- (void)planBisectStep {
    if (self.bisectResult != nil || self.diagDone.count < 6) {
        return;
    }
    if (self.bisectSuspects == nil) {
        DiagStep *bare = self.diagDone[2];
        DiagStep *polyfillsOnly = self.diagDone[3];
        DiagStep *transpilerOnly = self.diagDone[4];
        DiagStep *everything = self.diagDone[5];
        if (bare.crashed) {
            return;
        }
        if (polyfillsOnly.crashed) {
            self.bisectWithTranspiler = NO;
        } else if (everything.crashed && !transpilerOnly.crashed) {
            self.bisectWithTranspiler = YES;
        } else {
            return;
        }
        self.bisectSuspects = [PolyfillsLoader entries];
    }

    NSArray<PolyfillEntry *> *suspects = self.bisectSuspects;
    if (suspects.count == 0) {
        return;
    }
    NSArray<PolyfillEntry *> *testing = suspects.count == 1
        ? suspects
        : [suspects subarrayWithRange:NSMakeRange(0, suspects.count / 2)];
    self.bisectTesting = testing;

    NSString *name = suspects.count == 1
        ? [NSString stringWithFormat:@"confirm %@", suspects.firstObject.name]
        : [NSString stringWithFormat:@"bisect %lu of %lu polyfills",
           (unsigned long)testing.count, (unsigned long)suspects.count];
    DiagStep *step = [DiagStep named:name
                              claude:YES
                          transpiler:self.bisectWithTranspiler
                           polyfills:testing];
    step.isBisect = YES;
    [self.diagQueue addObject:step];
}

- (void)bisectStepEnded:(DiagStep *)step {
    NSArray<PolyfillEntry *> *suspects = self.bisectSuspects;
    NSArray<PolyfillEntry *> *testing = self.bisectTesting;
    if (suspects.count <= 1) {
        NSString *file = suspects.firstObject.name ?: @"?";
        self.bisectResult = step.crashed
            ? [NSString stringWithFormat:@"Culprit: polyfill %@ (crashes on its own)", file]
            : [NSString stringWithFormat:@"Suspect: polyfill %@ (not alone: needs a combination)", file];
        return;
    }
    // Assumes a single culprit: if the tested half survives, it is in the other half.
    self.bisectSuspects = step.crashed
        ? testing
        : [suspects subarrayWithRange:NSMakeRange(testing.count, suspects.count - testing.count)];
}

- (NSString *)diagnosticsVerdict {
    if (self.diagDone.count < 6) {
        return @"incomplete";
    }
    DiagStep *testBare = self.diagDone[0];
    DiagStep *testAll = self.diagDone[1];
    DiagStep *bare = self.diagDone[2];
    DiagStep *polyfillsOnly = self.diagDone[3];
    DiagStep *transpilerOnly = self.diagDone[4];
    DiagStep *everything = self.diagDone[5];

    if (testBare.crashed) return @"WebKit crashes even on a blank page.";
    if (bare.crashed) return @"claude.ai crashes this WebKit even with only the grid fix: the site, not the app's scripts.";
    if (self.bisectResult != nil) return self.bisectResult;
    if (testAll.crashed) return @"The injected scripts crash even a blank page.";
    if (polyfillsOnly.crashed && transpilerOnly.crashed) return @"Polyfills and transpiler each crash claude.ai.";
    if (polyfillsOnly.crashed) return @"The polyfills crash claude.ai.";
    if (transpilerOnly.crashed) return @"legacy-transpiler.js / patch.js crash claude.ai.";
    if (everything.crashed) return @"Only all scripts together crash claude.ai.";
    return @"No step crashed: the first crash did not happen again.";
}

- (NSString *)diagnosticsReport {
    struct utsname systemInfo;
    uname(&systemInfo);
    NSOperatingSystemVersion os = [[NSProcessInfo processInfo] operatingSystemVersion];

    NSMutableString *report = [NSMutableString stringWithFormat:@"iOS %ld.%ld.%ld · %s · %lu polyfills\n",
                               (long)os.majorVersion, (long)os.minorVersion, (long)os.patchVersion,
                               systemInfo.machine, (unsigned long)[PolyfillsLoader entries].count];
    if (self.diagTrigger != nil) {
        [report appendFormat:@"First crash: %@\n", self.diagTrigger];
    }

    NSUInteger number = 1;
    NSMutableArray<NSString *> *bisectSteps = [NSMutableArray array];
    for (DiagStep *step in self.diagDone) {
        if (step.isBisect) {
            [bisectSteps addObject:[NSString stringWithFormat:@"%lu%@",
                                    (unsigned long)step.polyfills.count, step.crashed ? @"✗" : @"✓"]];
            continue;
        }
        [report appendFormat:@"%lu. %@: %@\n", (unsigned long)number++, step.name, step.outcome];
    }
    if (bisectSteps.count > 0) {
        [report appendFormat:@"Bisect (%@): %@\n",
         self.bisectWithTranspiler ? @"with transpiler" : @"polyfills only",
         [bisectSteps componentsJoinedByString:@" "]];
    }
    [report appendFormat:@"Verdict: %@", [self diagnosticsVerdict]];
    return report;
}

- (void)finishDiagnostics {
    self.diagnosticsRunning = NO;
    self.diagCurrent = nil;
    [self.diagTimer invalidate];
    self.diagTimer = nil;

    NSString *report = [self diagnosticsReport];
    [[NSUserDefaults standardUserDefaults] setObject:report forKey:kLastDiagnosticsReportKey];
    NSLog(@"[diagnostics] report\n%@", report);

    // Park the web view on a blank page so nothing left running from the last step
    // can crash and start the diagnostics over while the report is up. Reload and
    // Continue reinstall the normal scripts and go back to claude.ai.
    [self installUserScriptsWithTranspiler:NO polyfills:nil];
    [self.webView loadHTMLString:@"<html><body></body></html>"
                         baseURL:[NSURL URLWithString:@"https://claude.ai/iiiancli-done"]];
    [self showLoadingOverlay];
    [self showFailure:@"Diagnostics finished. Tap the report to copy it." details:report];
}

/// YES while the web view shows one of the diagnostics' own pages.
- (BOOL)showingDiagnosticsPage {
    NSURL *url = self.webView.URL;
    return [url.host isEqualToString:@"claude.ai"] && [url.path hasPrefix:@"/iiiancli"];
}

- (void)reloadClaudeAfterFailure {
    if (self.webView.URL == nil || [self showingDiagnosticsPage]) {
        [self installNormalUserScripts];
        [self.webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:kClaudeURL]]];
    } else {
        [self.webView reload];
    }
}

#pragma mark - WKScriptMessageHandler

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message
{
    if ([message.name isEqualToString:@"loadingStatus"]) {
        NSDictionary *body = [message.body isKindOfClass:NSDictionary.class] ? message.body : nil;
        id stage = body[@"stage"];
        if ([stage isEqual:@"trace"]) {
            NSString *text = [body[@"text"] isKindOfClass:NSString.class] ? body[@"text"] : nil;
            [self addTrace:text];
            if ([text hasPrefix:@"error "] || [text hasPrefix:@"load error "]) {
                self.pageErrors += 1;
            }
            return;
        }
        if ([stage isEqual:@"boot"]) {
            [self addTrace:@"patch.js running"];
        }
        if ([stage isEqual:@"error"] && [body[@"message"] isKindOfClass:NSString.class]) {
            [self notePageError:body[@"message"]];
        }
        if ([stage isEqual:@"ready"]) {
            [self.nativeTranspiler startPrefetching];
            self.consecutiveCrashes = 0;
            [self addTrace:@"ready"];
            if (self.diagnosticsRunning) {
                [self endDiagStepCrashed:NO outcome:@"ready"];
                return;
            }
        }
        if (self.diagnosticsRunning) {
            return;
        }
        [self handleLoadingStatus:message.body];
        return;
    }

    if ([message.name isEqualToString:@"moduleLoader"]) {
        [self handleModuleRequest:message.body];
        return;
    }

    if (![message.name isEqualToString:@"patchScript"]) {
        return;
    }

    NSString *code = message.body;
    NSString *file = nil;
    if ([message.body isKindOfClass:NSDictionary.class]) {
        code = message.body[@"code"];
        file = message.body[@"file"];
    }
    if (![code isKindOfClass:NSString.class]) {
        return;
    }

    [self evaluateModuleCode:code file:file];
}

#pragma mark - Native module loading

/// The page asks for a module; the app fetches and transpiles it off the web
/// process, then evaluates the result into the page.
- (void)handleModuleRequest:(id)body {
    if (![body isKindOfClass:NSDictionary.class]) {
        return;
    }
    NSString *prefetch = body[@"prefetch"];
    if ([prefetch isKindOfClass:NSString.class] && prefetch.length > 0) {
        // A module the page will want soon: compile it in the background.
        [self.nativeTranspiler prefetchModule:prefetch userAgent:self.webView.customUserAgent];
        return;
    }
    NSString *src = body[@"src"];
    if (![src isKindOfClass:NSString.class] || src.length == 0) {
        return;
    }
    NSString *file = [body[@"file"] isKindOfClass:NSString.class] ? body[@"file"] : src.lastPathComponent;
    NSString *sourceCode = [body[@"code"] isKindOfClass:NSString.class] ? body[@"code"] : nil;
    NSString *userAgent = [body[@"userAgent"] isKindOfClass:NSString.class] ? body[@"userAgent"] : nil;

    if ([body[@"failed"] boolValue]) {
        // The page could not download it either.
        self.pendingTranspiles = MAX(0, self.pendingTranspiles - 1);
        NSString *detail = [NSString stringWithFormat:@"%@: download failed", file];
        [self recordErrorMessage:detail];
        if (self.moduleFailure == nil) {
            self.moduleFailure = detail;
        }
        return;
    }

    // A message carrying source is the page's answer to a fallback fetch of a
    // module that was already counted.
    if (sourceCode == nil) {
        self.pendingTranspiles += 1;
        self.modulesRequested += 1;
        [self addTrace:[NSString stringWithFormat:@"module %@", file]];
    }
    self.currentModule = file;
    [self noteActivity];
    [self noteSiteBuildFromFile:file];
    if ([self isLoadingOverlayVisible] && !self.diagnosticsRunning) {
        [self.loadingOverlay setStage:[self moduleStageText] detail:file];
    }

    NSInteger generation = self.pageGeneration;
    __weak typeof(self) weakSelf = self;
    [self.nativeTranspiler loadModule:src
                            userAgent:userAgent
                           sourceCode:sourceCode
                           completion:^(NSString *code, NativeModuleSource source,
                                        BOOL needsPageFetch, NSString *error) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf.pageGeneration) {
            // The page that asked is gone. The result is cached for the next one.
            return;
        }
        if (needsPageFetch) {
            NSString *js = [NSString stringWithFormat:
                            @"window.__iiianFetchModule && window.__iiianFetchModule(%@); 0",
                            [strongSelf jsonStringLiteral:src]];
            [strongSelf.webView evaluateJavaScript:js completionHandler:nil];
            return;
        }

        strongSelf.pendingTranspiles = MAX(0, strongSelf.pendingTranspiles - 1);
        [strongSelf noteActivity];
        if (code == nil) {
            NSString *detail = [NSString stringWithFormat:@"%@: %@", file, error ?: @"transpile failed"];
            [strongSelf recordErrorMessage:detail];
            if (strongSelf.moduleFailure == nil) {
                strongSelf.moduleFailure = detail;
            }
            return;
        }
        if (source == NativeModuleSourceCache) {
            strongSelf.modulesFromCache += 1;
        } else {
            strongSelf.modulesCompiled += 1;
        }
        [strongSelf evaluateModuleCode:code file:file];
    }];
}

- (NSString *)jsonStringLiteral:(NSString *)string {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@[string] options:0 error:nil];
    NSString *array = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (array.length < 2) {
        return @"''";
    }
    return [array substringWithRange:NSMakeRange(1, array.length - 2)];
}

/// A new page is starting: results still in flight belong to the old one.
- (void)beginPageGeneration {
    self.pageGeneration += 1;
    self.pendingTranspiles = 0;
    self.modulesRequested = 0;
    self.modulesFromCache = 0;
    self.modulesCompiled = 0;
    self.modulesEvaluated = 0;
    self.currentModule = nil;
    self.pageErrors = 0;
    self.pageTrace = [NSMutableArray array];
    self.appMounted = NO;
    self.firstPageError = nil;
    self.pageStartedAt = [NSDate date];
    self.lastActivity = [NSDate date];
}

/// What the last page load got through, for the error screen.
- (NSString *)moduleDiagnostics {
    NSMutableString *text = [NSMutableString stringWithFormat:
        @"Modules: %ld requested · %ld cached · %ld compiled · %ld run · %ld compiling",
        (long)self.modulesRequested, (long)self.modulesFromCache, (long)self.modulesCompiled,
        (long)self.modulesEvaluated, (long)self.pendingTranspiles];
    if (self.currentModule != nil) {
        [text appendFormat:@"\nLast module: %@", self.currentModule];
    }
    [text appendFormat:@"\nApp memory available: %lu MB",
        (unsigned long)(os_proc_available_memory() / (1024 * 1024))];
    return text;
}

- (void)evaluateModuleCode:(NSString *)code file:(nullable NSString *)file {
    [self noteActivity];
    [self noteSiteBuildFromFile:file];
    if ([self isLoadingOverlayVisible]) {
        self.pendingScripts += 1;
        if (!self.diagnosticsRunning) {
            [self.loadingOverlay setStage:[self moduleStageText] detail:file];
        }
    }

    NSString *wrapped = [code stringByAppendingString:@"\n;'ok'"]; // always return a serializable value
    code = nil;

    __weak typeof(self) weakSelf = self;
    [self.webView evaluateJavaScript:wrapped completionHandler:^(id res, NSError *err) {
        // Log the file name, not the source: a module can be megabytes long.
        NSLog(@"[evaluateJavaScript]: %@ %@", err ? @"fail" : @"success", file ?: @"module");

        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        if (err) {
            NSString *reason = err.userInfo[@"WKJavaScriptExceptionMessage"] ?: err.localizedDescription;
            NSString *detail = [NSString stringWithFormat:@"%@: %@", file ?: @"module", reason];
            [strongSelf recordErrorMessage:detail];
            if (strongSelf.moduleFailure == nil) {
                strongSelf.moduleFailure = detail;
            }
        }
        [strongSelf noteActivity];
        strongSelf.modulesDone += 1;
        strongSelf.modulesEvaluated += 1;
        if ([strongSelf isLoadingOverlayVisible]) {
            strongSelf.pendingScripts = MAX(0, strongSelf.pendingScripts - 1);
            if (!strongSelf.diagnosticsRunning) {
                [strongSelf.loadingOverlay setStage:[strongSelf moduleStageText] detail:file];
                [strongSelf updateModuleProgress];
            }
        }
    }];
}

- (void)handleLoadingStatus:(id)body {
    if (![body isKindOfClass:NSDictionary.class] || ![self isLoadingOverlayVisible]) {
        return;
    }

    NSString *stage = body[@"stage"];
    NSString *file = body[@"file"];

    if ([stage isEqualToString:@"boot"]) {
        [self noteActivity];
        [self.loadingOverlay setStage:@"Patching JavaScript engine" detail:nil];
    } else if ([stage isEqualToString:@"download"]) {
        [self noteActivity];
        [self noteSiteBuildFromFile:file];
        [self.loadingOverlay setStage:self.modulesDone > 0 ? [self moduleStageText] : @"Downloading modules"
                              detail:file];
    } else if ([stage isEqualToString:@"ready"]) {
        self.pageReady = YES;
        if (self.showingFailure) {
            // The page rendered after all, so the error screen was premature.
            NSLog(@"[loading] page became ready after the error screen — dismissing it");
            [self finishLoading];
        }
    } else if ([stage isEqualToString:@"error"]) {
        NSString *jsMessage = [body[@"message"] isKindOfClass:NSString.class] ? body[@"message"] : @"Unknown JavaScript error";
        [self recordErrorMessage:jsMessage];
        if ([body[@"fatal"] boolValue]) {
            [self showFailure:@"Claude could not be started on this iOS version."
                      details:jsMessage];
        }
    }
}

#pragma mark - Transpiler updates

- (void)appDidBecomeActive {
    self.becameActiveAt = [NSDate date];
}

- (void)notePageError:(NSString *)message {
    if (self.firstPageError == nil && message.length > 0) {
        self.firstPageError = message;
    }
}

- (void)scheduleMountCheckAfter:(NSTimeInterval)delay {
    NSInteger generation = self.pageGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf checkAppMounted:generation];
    });
}

/// Polls until claude.ai's app is up. A page whose app never mounts once module
/// work has gone quiet failed to start: usually claude.ai shipped something the
/// transpiler cannot handle yet.
- (void)checkAppMounted:(NSInteger)generation {
    if (generation != self.pageGeneration || self.appMounted || self.diagnosticsRunning ||
        ![self.webView.URL.host hasSuffix:@"claude.ai"]) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    [self.webView evaluateJavaScript:kAppMountedScript completionHandler:^(id value, NSError *error) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || generation != strongSelf.pageGeneration) {
            return;
        }
        if ([value isEqual:@"ok"]) {
            strongSelf.appMounted = YES;
            [strongSelf finishUpdateBannerIfApplying];
            return;
        }
        if (![value isEqual:@"stuck"]) {
            // Not claude.ai's app page (yet): look again later.
            [strongSelf scheduleMountCheckAfter:kMountRecheck * 2];
            return;
        }
        BOOL active = UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
        NSTimeInterval quiet = MIN(-[strongSelf.lastActivity timeIntervalSinceNow],
                                   -[strongSelf.becameActiveAt timeIntervalSinceNow]);
        NSTimeInterval elapsed = -[strongSelf.pageStartedAt timeIntervalSinceNow];
        BOOL working = strongSelf.pendingTranspiles > 0 || quiet < kMountQuietBeforeVerdict;
        if (!active || (working && elapsed < kMountGiveUp)) {
            [strongSelf scheduleMountCheckAfter:strongSelf.applyingUpdate ? kMountCheckWhileUpdating : kMountRecheck];
            return;
        }
        [strongSelf appDidNotMount];
    }];
}

/// Asks GitHub for a newer transpiler: with one, the page is reloaded with it;
/// without, the user is told this claude.ai version is not supported yet.
- (void)appDidNotMount {
    if (self.handlingUnmountedPage) {
        return;
    }
    self.handlingUnmountedPage = YES;
    NSLog(@"[transpiler-update] claude.ai did not start (%@)", self.firstPageError ?: @"no error reported");
    if (self.applyingUpdate) {
        // The new transpiler did not get the app up either.
        self.applyingUpdate = NO;
        [self hideUpdateBanner];
    }
    __weak typeof(self) weakSelf = self;
    [[TranspilerUpdater shared] checkForUpdate:^(TranspilerUpdateResult result, NSString *detail) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        strongSelf.handlingUnmountedPage = NO;
        if (result == TranspilerUpdateResultUpdated) {
            [strongSelf applyTranspilerUpdate];
        } else {
            [strongSelf hideUpdateBanner];
            [strongSelf showUnsupportedAlert:result detail:detail];
        }
    }];
}

/// Switches to the updater's current transpiler and loads claude.ai again.
- (void)applyTranspilerUpdate {
    NSLog(@"[transpiler-update] reloading with revision %ld", (long)[TranspilerUpdater shared].currentRevision);
    self.bannerDownload = nil;
    self.applyingUpdate = YES;
    [self ensureUpdateBanner];
    [self.updateBanner setTitle:@"새 변환기 적용 중…"
                         detail:[NSString stringWithFormat:@"r%ld", (long)[TranspilerUpdater shared].currentRevision]];
    [self.updateBanner setProgress:kBannerDownloadShare animated:YES];
    [self startBannerTimer];
    [self.nativeTranspiler reloadTranspilerSource:[TranspilerUpdater shared].currentSource];
    [self installNormalUserScripts];
    [self.webView loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:kClaudeURL]]];
}

- (void)showUnsupportedAlert:(TranspilerUpdateResult)result detail:(nullable NSString *)detail {
    if (self.presentedViewController != nil) {
        return;
    }
    NSString *why = result == TranspilerUpdateResultFailed
        ? [NSString stringWithFormat:@"GitHub에서 새 변환기를 확인하지 못했어요 (%@). 인터넷 연결을 확인하고 다시 시도해 주세요.",
           detail ?: @"연결 실패"]
        : @"GitHub에도 아직 이 버전을 지원하는 변환기가 없어요. 수정본이 올라오면 앱을 다시 켤 때 자동으로 받아서 적용해요.";
    NSMutableString *message = [NSMutableString stringWithFormat:
        @"claude.ai가 업데이트되어 화면을 불러오지 못했어요.\n\n%@\n\n변환기 r%ld",
        why, (long)[TranspilerUpdater shared].currentRevision];
    if (self.firstPageError.length > 0) {
        NSString *error = self.firstPageError.length > 200
            ? [[self.firstPageError substringToIndex:200] stringByAppendingString:@"…"]
            : self.firstPageError;
        [message appendFormat:@"\n오류: %@", error];
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"아직 지원하지 않는 claude.ai 버전"
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"다시 시도" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [[TranspilerUpdater shared] checkForUpdate:^(TranspilerUpdateResult again, NSString *againDetail) {
            typeof(self) strongSelf = weakSelf;
            if (again == TranspilerUpdateResultUpdated) {
                [strongSelf applyTranspilerUpdate];
            } else {
                [strongSelf hideUpdateBanner];
                [strongSelf reloadClaudeAfterFailure];
            }
        }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"닫기" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Update banner

- (void)ensureUpdateBanner {
    if (self.updateBanner == nil) {
        self.updateBanner = [[TranspilerUpdateBanner alloc] initWithFrame:CGRectZero];
        [self.updateBanner showInView:self.view];
    }
}

- (void)showDownloadBannerFrom:(NSInteger)from to:(NSInteger)to progress:(NSProgress *)progress {
    if (self.diagnosticsRunning) {
        return;
    }
    self.bannerDownload = progress;
    [self ensureUpdateBanner];
    [self.updateBanner setTitle:@"새 변환기 받는 중…"
                         detail:[NSString stringWithFormat:@"r%ld → r%ld", (long)from, (long)to]];
    [self.updateBanner setProgress:0.03f animated:NO];
    [self startBannerTimer];
}

- (void)startBannerTimer {
    if (self.bannerTimer != nil) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    self.bannerTimer = [NSTimer scheduledTimerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *timer) {
        [weakSelf bannerTick];
    }];
}

- (void)stopBannerTimer {
    [self.bannerTimer invalidate];
    self.bannerTimer = nil;
}

/// Download: bytes received, or a slow creep when the size is unknown. Reload:
/// modules run so far, approaching the end without reaching it.
- (void)bannerTick {
    TranspilerUpdateBanner *banner = self.updateBanner;
    if (banner == nil) {
        [self stopBannerTimer];
        return;
    }
    if (self.bannerDownload != nil) {
        NSProgress *download = self.bannerDownload;
        float fraction = download.totalUnitCount > 0
            ? (float)download.fractionCompleted
            : MIN(0.9f, banner.progress / kBannerDownloadShare + 0.05f);
        [banner setProgress:kBannerDownloadShare * fraction animated:YES];
    } else if (self.applyingUpdate) {
        float done = 1.0f - expf(-(float)self.modulesEvaluated / 200.0f);
        [banner setProgress:kBannerDownloadShare + (0.95f - kBannerDownloadShare) * done animated:YES];
    }
}

- (void)finishUpdateBannerIfApplying {
    if (!self.applyingUpdate) {
        return;
    }
    self.applyingUpdate = NO;
    [self stopBannerTimer];
    [self.updateBanner finishWithTitle:@"새 변환기 적용 완료"
                                detail:[NSString stringWithFormat:@"r%ld", (long)[TranspilerUpdater shared].currentRevision]];
    self.updateBanner = nil;
}

- (void)hideUpdateBanner {
    [self stopBannerTimer];
    self.bannerDownload = nil;
    [self.updateBanner dismiss];
    self.updateBanner = nil;
}

@end
