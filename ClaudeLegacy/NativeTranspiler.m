//
//  NativeTranspiler.m
//  ClaudeLegacy
//

#import "NativeTranspiler.h"
#import "TranspilerUpdater.h"

#import <CommonCrypto/CommonDigest.h>
#import <JavaScriptCore/JavaScriptCore.h>
#import <WebKit/WebKit.h>

/// Transpiles running at once, one per web worker. A web worker is a hidden web
/// view in its own process, where JavaScript gets JIT: claude.ai's biggest chunk
/// takes 0.2-0.4s there against 4.2s in a JSContext (apps get no JIT). Without a
/// free web worker a transpile runs in a JSContext with its own JSVirtualMachine.
static const NSInteger kWorkerCount = 3;

/// How long a transpile waits for the web workers to finish loading before it
/// takes the slow JSContext path instead.
static const NSTimeInterval kWebWorkerStartupWait = 5;

/// A web worker that takes longer than this is reloaded and the module is
/// transpiled in a JSContext.
static const NSTimeInterval kWebTranspileTimeout = 60;

/// Reloads after a web worker's process dies before it is given up for good.
static const NSInteger kWebWorkerMaxRestarts = 5;

/// How soon a module is needed.
typedef NS_ENUM(NSInteger, JobPriority) {
    /// A hint from the page about later (modulepreload, chunk lists).
    JobPriorityHint = 0,
    /// Statically imported by a module the page is loading: it will be asked for
    /// as soon as that module runs.
    JobPriorityDependency = 1,
    /// The page is waiting for it.
    JobPriorityUrgent = 2,
};

/// Static imports in a module's source: `import{a}from"./x.js"`, `export*from"./y.js"`,
/// `import"./z.js"`. A stray match inside a string only costs an extra download.
static NSArray<NSString *> *StaticImports(NSString *code) {
    static NSRegularExpression *pattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pattern = [NSRegularExpression
            regularExpressionWithPattern:@"(?:^|[;}\\s])(?:import|export)\\s*(?:[\\w$\\{\\},*\\s]+from\\s*)?[\"']\\./([\\w.-]+\\.js)[\"']"
                                 options:0
                                   error:nil];
    });
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    [pattern enumerateMatchesInString:code options:0 range:NSMakeRange(0, code.length)
                           usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
        [names addObject:[code substringWithRange:[match rangeAtIndex:1]]];
    }];
    return names.array;
}

typedef void (^ModuleCompletion)(NSString *_Nullable code,
                                 NativeModuleSource source,
                                 BOOL needsPageFetch,
                                 NSString *_Nullable error);

static NSString *SHA256Hex(NSString *string) {
    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

/// One module being downloaded or transpiled, and everyone waiting for it.
@interface ModuleJob : NSObject
@property (nonatomic, copy) NSString *src;
@property (nonatomic, strong) NSMutableArray<ModuleCompletion> *waiters;
@property (nonatomic, assign) JobPriority priority;
@property (nonatomic, copy, nullable) NSString *userAgent;
@property (nonatomic, strong, nullable) NSOperation *operation;
@property (nonatomic, strong, nullable) NSURLSessionDataTask *task;
@end

@implementation ModuleJob
@end

/// A hidden web view that runs legacy-transpiler.js. Main thread only.
@interface WebTranspileWorker : NSObject <WKNavigationDelegate>
@property (nonatomic, strong) WKWebView *webView;
/// legacy-transpiler.js and its init, run once the empty page has loaded.
@property (nonatomic, copy) NSString *bootScript;
@property (nonatomic, assign) BOOL ready;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, assign) BOOL failed;
@property (nonatomic, assign) NSInteger restarts;
/// Bumped on every (re)load, so a reply from before a reload is ignored.
@property (nonatomic, assign) NSInteger generation;
- (void)load;
- (void)restart;
@end

@implementation WebTranspileWorker

- (void)load {
    self.generation += 1;
    self.ready = NO;
    self.busy = NO;
    self.failed = NO;
    [self.webView loadHTMLString:@"<!DOCTYPE html><meta charset=\"utf-8\"><title>transpiler</title>"
                                 "<style>html{background:transparent}</style>" baseURL:nil];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    NSInteger generation = self.generation;
    [webView evaluateJavaScript:self.bootScript
              completionHandler:^(id value, NSError *error) {
        if (generation != self.generation) {
            return;
        }
        self.ready = [value isKindOfClass:NSNumber.class] && [value boolValue];
        if (!self.ready) {
            NSLog(@"[native-transpiler] web worker did not start: %@", error);
            self.failed = YES;
        }
    }];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    self.failed = YES;
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    self.failed = YES;
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    NSLog(@"[native-transpiler] web worker process ended");
    [self restart];
}

- (void)restart {
    self.ready = NO;
    self.busy = NO;
    if (++self.restarts > kWebWorkerMaxRestarts) {
        self.generation += 1;
        self.failed = YES;
        return;
    }
    [self load];
}

@end

@interface NativeTranspiler ()

@property (nonatomic, copy) NSString *baseURL;
@property (nonatomic, copy) NSString *iOSVersion;
// Read from work threads; replaced on the main thread by -reloadTranspilerSource:.
@property (atomic, copy, nullable) NSString *transpilerSource;
@property (atomic, copy, nullable) NSString *cacheDirectory;
/// Bumped whenever the transpiler is replaced: work started before that is not cached.
@property (atomic, assign) NSInteger sourceGeneration;
/// The worker boot script's options, kept for reloads. Main thread only.
@property (nonatomic, copy, nullable) NSString *bootOptions;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSOperationQueue *workQueue;

// Only touched on stateQueue.
@property (nonatomic, strong) dispatch_queue_t stateQueue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, ModuleJob *> *jobs;
@property (nonatomic, strong) NSMutableArray<NSArray<NSString *> *> *pendingPrefetches;
@property (nonatomic, assign) BOOL prefetching;

// Guarded by @synchronized(idleContexts).
@property (nonatomic, strong) NSMutableArray<JSContext *> *idleContexts;

// Main thread only.
@property (nonatomic, strong) NSMutableArray<WebTranspileWorker *> *webWorkers;

@property (atomic, readwrite) NSInteger prefetchedCount;

@end

@implementation NativeTranspiler

- (instancetype)initWithBaseURL:(NSString *)baseURL iOSVersion:(NSString *)iOSVersion {
    self = [super init];
    if (self) {
        _baseURL = [baseURL copy];
        _iOSVersion = [iOSVersion copy];
        _stateQueue = dispatch_queue_create("iiiancli.transpiler.state", DISPATCH_QUEUE_SERIAL);
        _jobs = [NSMutableDictionary dictionary];
        _pendingPrefetches = [NSMutableArray array];
        _idleContexts = [NSMutableArray array];

        _workQueue = [[NSOperationQueue alloc] init];
        _workQueue.name = @"iiiancli.transpiler.work";
        _workQueue.maxConcurrentOperationCount = kWorkerCount;
        _workQueue.qualityOfService = NSQualityOfServiceUserInitiated;

        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.HTTPShouldSetCookies = NO;
        config.HTTPMaximumConnectionsPerHost = 6;
        _session = [NSURLSession sessionWithConfiguration:config];

        // The newest verified copy: one downloaded from GitHub, or the bundled one.
        _transpilerSource = [TranspilerUpdater shared].currentSource;
        [self setUpCacheDirectory];
    }
    return self;
}

#pragma mark - Cache

/// One directory per transpiler build and iOS version: a change to either can
/// change the output, so older results are dropped.
- (void)setUpCacheDirectory {
    if (self.transpilerSource.length == 0) {
        return;
    }
    NSString *key = [SHA256Hex([NSString stringWithFormat:@"%@|%@|minify", self.transpilerSource, self.iOSVersion])
                     substringToIndex:16];
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *root = [caches stringByAppendingPathComponent:@"transpiled"];
    NSString *dir = [root stringByAppendingPathComponent:key];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    self.cacheDirectory = dir;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *item in [fm contentsOfDirectoryAtPath:root error:nil] ?: @[]) {
            if (![item isEqualToString:key]) {
                [fm removeItemAtPath:[root stringByAppendingPathComponent:item] error:nil];
            }
        }
    });
}

- (nullable NSString *)cachePathForModule:(NSString *)src {
    return self.cacheDirectory
        ? [self.cacheDirectory stringByAppendingPathComponent:[SHA256Hex(src) stringByAppendingString:@".js"]]
        : nil;
}

- (nullable NSString *)cachedModule:(NSString *)src {
    NSString *path = [self cachePathForModule:src];
    if (path == nil || ![NSFileManager.defaultManager fileExistsAtPath:path]) {
        return nil;
    }
    NSString *code = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    return code.length > 0 ? code : nil;
}

#pragma mark - Requests

- (void)loadModule:(NSString *)src
         userAgent:(NSString *)userAgent
        sourceCode:(NSString *)sourceCode
        completion:(ModuleCompletion)completion {
    ModuleCompletion onMain = ^(NSString *code, NativeModuleSource source, BOOL needsPageFetch, NSString *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(code, source, needsPageFetch, error);
        });
    };

    dispatch_async(self.stateQueue, ^{
        ModuleJob *job = self.jobs[src];
        if (job != nil) {
            // Already on its way, maybe as a prefetch: wait for it, and move it up.
            [job.waiters addObject:onMain];
            [self raiseJob:job to:JobPriorityUrgent];
            return;
        }

        if (sourceCode == nil) {
            NSString *cached = [self cachedModule:src];
            if (cached != nil) {
                onMain(cached, NativeModuleSourceCache, NO, nil);
                return;
            }
        }

        job = [[ModuleJob alloc] init];
        job.src = src;
        job.priority = JobPriorityUrgent;
        job.userAgent = userAgent;
        job.waiters = [NSMutableArray arrayWithObject:onMain];
        self.jobs[src] = job;
        if (sourceCode != nil) {
            [self enqueueTranspileForJob:job code:sourceCode];
        } else {
            [self downloadJob:job userAgent:userAgent];
        }
    });
}

- (void)prefetchModule:(NSString *)src userAgent:(NSString *)userAgent {
    dispatch_async(self.stateQueue, ^{
        if (!self.prefetching) {
            [self.pendingPrefetches addObject:@[src, userAgent ?: @""]];
            return;
        }
        [self schedulePrefetch:src userAgent:userAgent];
    });
}

- (void)startPrefetching {
    dispatch_async(self.stateQueue, ^{
        if (self.prefetching) {
            return;
        }
        self.prefetching = YES;
        NSArray<NSArray<NSString *> *> *pending = [self.pendingPrefetches copy];
        [self.pendingPrefetches removeAllObjects];
        NSLog(@"[native-transpiler] prefetching %lu modules", (unsigned long)pending.count);
        for (NSArray<NSString *> *item in pending) {
            [self schedulePrefetch:item[0] userAgent:item[1]];
        }
    });
}

/// On stateQueue.
- (void)schedulePrefetch:(NSString *)src userAgent:(NSString *)userAgent {
    [self scheduleModule:src userAgent:userAgent priority:JobPriorityHint];
}

/// Starts a module nobody waits for yet, unless it is cached or on its way
/// (then only its priority may go up). On stateQueue.
- (void)scheduleModule:(NSString *)src userAgent:(NSString *)userAgent priority:(JobPriority)priority {
    ModuleJob *existing = self.jobs[src];
    if (existing != nil) {
        [self raiseJob:existing to:priority];
        return;
    }
    NSString *path = [self cachePathForModule:src];
    if (path != nil && [NSFileManager.defaultManager fileExistsAtPath:path]) {
        return;
    }
    ModuleJob *job = [[ModuleJob alloc] init];
    job.src = src;
    job.priority = priority;
    job.userAgent = userAgent;
    job.waiters = [NSMutableArray array];
    self.jobs[src] = job;
    [self downloadJob:job userAgent:userAgent];
}

static float TaskPriority(JobPriority priority) {
    switch (priority) {
        case JobPriorityUrgent: return NSURLSessionTaskPriorityHigh;
        case JobPriorityDependency: return 0.75f;
        case JobPriorityHint: return NSURLSessionTaskPriorityLow;
    }
    return NSURLSessionTaskPriorityDefault;
}

static NSOperationQueuePriority OperationPriority(JobPriority priority) {
    switch (priority) {
        case JobPriorityUrgent: return NSOperationQueuePriorityVeryHigh;
        case JobPriorityDependency: return NSOperationQueuePriorityHigh;
        case JobPriorityHint: return NSOperationQueuePriorityVeryLow;
    }
    return NSOperationQueuePriorityNormal;
}

/// On stateQueue. Only affects a download or operation that is still waiting,
/// which is the point.
- (void)raiseJob:(ModuleJob *)job to:(JobPriority)priority {
    if (job.priority >= priority) {
        return;
    }
    job.priority = priority;
    job.task.priority = TaskPriority(priority);
    job.operation.queuePriority = OperationPriority(priority);
}

/// The static imports of a module will be asked for as soon as it runs: start
/// them now, in parallel, instead of one round trip per level of the import
/// graph. On stateQueue.
- (void)scheduleDependenciesOf:(ModuleJob *)job imports:(NSArray<NSString *> *)imports {
    if (imports.count == 0) {
        return;
    }
    NSURL *base = [[NSURL URLWithString:job.src] URLByDeletingLastPathComponent];
    if (base == nil) {
        return;
    }
    // A hint's dependencies are hints too; anything else's are needed soon.
    JobPriority priority = job.priority == JobPriorityHint ? JobPriorityHint : JobPriorityDependency;
    if (priority == JobPriorityHint && !self.prefetching) {
        return;
    }
    for (NSString *name in imports) {
        NSString *child = [base URLByAppendingPathComponent:name].absoluteString;
        if (child.length > 0) {
            [self scheduleModule:child userAgent:job.userAgent priority:priority];
        }
    }
}

#pragma mark - Work

/// On stateQueue.
- (void)downloadJob:(ModuleJob *)job userAgent:(NSString *)userAgent {
    NSURL *url = [NSURL URLWithString:job.src];
    if (url == nil || url.host == nil) {
        [self finishJob:job code:nil source:NativeModuleSourceCompiled needsPageFetch:YES error:nil];
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 60;
    if (userAgent.length > 0) {
        [request setValue:userAgent forHTTPHeaderField:@"User-Agent"];
    }
    [request setValue:@"https://claude.ai" forHTTPHeaderField:@"Origin"];
    [request setValue:@"https://claude.ai/" forHTTPHeaderField:@"Referer"];

    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request
                                                 completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        NSString *code = nil;
        if (!error && status >= 200 && status < 300 && data.length > 0) {
            code = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        } else {
            NSLog(@"[native-transpiler] download failed %@ (%ld) %@", job.src, (long)status, error);
        }
        // Off the state queue: scanning a big module takes a moment.
        NSArray<NSString *> *imports = code != nil ? StaticImports(code) : @[];
        dispatch_async(self.stateQueue, ^{
            job.task = nil;
            if (code == nil) {
                [self finishJob:job code:nil source:NativeModuleSourceCompiled needsPageFetch:YES error:nil];
            } else {
                [self scheduleDependenciesOf:job imports:imports];
                [self enqueueTranspileForJob:job code:code];
            }
        });
    }];
    task.priority = TaskPriority(job.priority);
    job.task = task;
    [task resume];
}

/// On stateQueue.
- (void)enqueueTranspileForJob:(ModuleJob *)job code:(NSString *)code {
    __weak typeof(self) weakSelf = self;
    NSString *src = job.src;
    NSBlockOperation *operation = [NSBlockOperation blockOperationWithBlock:^{
        typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil) {
            return;
        }
        NSString *error = nil;
        NSInteger generation = strongSelf.sourceGeneration;
        NSString *path = [strongSelf cachePathForModule:src];
        NSString *result = [strongSelf transpileOnWeb:src code:code];
        if (result == nil) {
            result = [strongSelf transpile:src code:code error:&error];
        }
        // The transpiler was replaced meanwhile: this output may be the old one's.
        if (result.length > 0 && path != nil && generation == strongSelf.sourceGeneration) {
            [result writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        dispatch_async(strongSelf.stateQueue, ^{
            [strongSelf finishJob:job code:result source:NativeModuleSourceCompiled needsPageFetch:NO error:error];
        });
    }];
    operation.queuePriority = OperationPriority(job.priority);
    operation.qualityOfService = job.priority == JobPriorityHint
        ? NSQualityOfServiceUtility : NSQualityOfServiceUserInitiated;
    job.operation = operation;
    [self.workQueue addOperation:operation];
}

/// On stateQueue.
- (void)finishJob:(ModuleJob *)job
             code:(NSString *)code
           source:(NativeModuleSource)source
   needsPageFetch:(BOOL)needsPageFetch
            error:(NSString *)error {
    if (self.jobs[job.src] == job) {
        [self.jobs removeObjectForKey:job.src];
    }
    job.operation = nil;
    job.task = nil;
    if (code != nil && job.waiters.count == 0) {
        self.prefetchedCount += 1;
    }
    for (ModuleCompletion waiter in job.waiters) {
        waiter(code, source, needsPageFetch, error);
    }
    [job.waiters removeAllObjects];
}

#pragma mark - Web workers

- (void)attachWebWorkersToView:(UIView *)view {
    if (self.webWorkers != nil || self.transpilerSource.length == 0) {
        return;
    }
    if (@available(iOS 14.0, *)) {
    } else {
        return; // callAsyncJavaScript is iOS 14+
    }
    NSString *bootScript = [self workerBootScript];

    self.webWorkers = [NSMutableArray array];
    for (NSInteger i = 0; i < kWorkerCount; i++) {
        WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
        // Its own process pool: its own process, so the workers run in parallel
        // with each other and with the page.
        config.processPool = [[WKProcessPool alloc] init];
        // The default store, like the page's. These views never touch the
        // network, but a non-persistent store made at launch kept the saved
        // cookies from loading before the page's first request: every launch
        // came up signed out.
        config.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
        WebTranspileWorker *worker = [[WebTranspileWorker alloc] init];
        // 1x1 and behind everything: WebKit treats a web view outside a window,
        // or hidden, as not visible and may suspend its process.
        worker.webView = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 1, 1) configuration:config];
        worker.webView.userInteractionEnabled = NO;
        worker.webView.opaque = NO;
        worker.webView.backgroundColor = UIColor.clearColor;
        worker.webView.navigationDelegate = worker;
        worker.bootScript = bootScript;
        [view insertSubview:worker.webView atIndex:0];
        [self.webWorkers addObject:worker];
        [worker load];
    }
}

/// legacy-transpiler.js and its init, for a web worker. Main thread only.
- (NSString *)workerBootScript {
    if (self.bootOptions == nil) {
        NSDictionary *options = @{
            @"BASE_URL": self.baseURL,
            @"minify": @YES,
            @"target": @{ @"platform": @"iOS", @"version": self.iOSVersion },
        };
        NSData *json = [NSJSONSerialization dataWithJSONObject:options options:0 error:nil];
        self.bootOptions = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    }
    return [NSString stringWithFormat:
        @"var console = { log: function(){}, warn: function(){}, error: function(){} };\n%@\n;"
         "(function () { try { LegacyTranspiler.init(%@); return typeof LegacyTranspiler.transpile === 'function'; }"
         " catch (e) { return false; } })()",
        self.transpilerSource, self.bootOptions];
}

- (void)reloadTranspilerSource:(NSString *)source {
    if (source.length == 0 || [source isEqualToString:self.transpilerSource]) {
        return;
    }
    self.sourceGeneration += 1;
    self.transpilerSource = source;
    [self setUpCacheDirectory];
    @synchronized (self.idleContexts) {
        [self.idleContexts removeAllObjects];
    }
    // Jobs in flight use the old transpiler: let them finish for whoever waits,
    // but make the next request for the same module start over.
    dispatch_async(self.stateQueue, ^{
        [self.jobs removeAllObjects];
    });
    NSString *bootScript = [self workerBootScript];
    for (WebTranspileWorker *worker in self.webWorkers) {
        worker.bootScript = bootScript;
        worker.restarts = 0;
        [worker load];
    }
    NSLog(@"[native-transpiler] transpiler replaced (revision %ld)",
          (long)[TranspilerUpdater shared].currentRevision);
}

/// Main thread. A ready worker with nothing to do, or nil. `loading` says
/// whether one may still become ready.
- (nullable WebTranspileWorker *)idleWebWorker:(BOOL *)loading {
    *loading = NO;
    for (WebTranspileWorker *worker in self.webWorkers) {
        if (worker.failed) {
            continue;
        }
        if (!worker.ready) {
            *loading = YES;
            continue;
        }
        if (!worker.busy) {
            return worker;
        }
    }
    return nil;
}

/// Runs on a work queue thread. nil when no web worker could do it: the caller
/// then uses a JSContext, which also reports any real transpile error.
- (nullable NSString *)transpileOnWeb:(NSString *)src code:(NSString *)code {
    if (@available(iOS 14.0, *)) {
        NSDate *start = [NSDate date];
        while (YES) {
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            __block BOOL taken = NO;
            __block BOOL loading = NO;
            __block NSString *result = nil;
            __block WebTranspileWorker *used = nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                WebTranspileWorker *worker = [self idleWebWorker:&loading];
                if (worker == nil) {
                    dispatch_semaphore_signal(done);
                    return;
                }
                taken = YES;
                used = worker;
                worker.busy = YES;
                NSInteger generation = worker.generation;
                [worker.webView callAsyncJavaScript:@"return LegacyTranspiler.transpile(src, code);"
                                          arguments:@{ @"src": src, @"code": code }
                                            inFrame:nil
                                     inContentWorld:WKContentWorld.pageWorld
                                  completionHandler:^(id value, NSError *error) {
                    if (worker.generation == generation) {
                        worker.busy = NO;
                    }
                    if ([value isKindOfClass:NSString.class] && [value length] > 0) {
                        result = value;
                    } else {
                        NSLog(@"[native-transpiler] web worker failed on %@: %@", src.lastPathComponent, error);
                    }
                    dispatch_semaphore_signal(done);
                }];
            });
            long timedOut = dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW,
                                                                        (int64_t)(kWebTranspileTimeout * NSEC_PER_SEC)));
            if (timedOut != 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    NSLog(@"[native-transpiler] web worker timed out on %@", src.lastPathComponent);
                    [used restart];
                });
                return nil;
            }
            if (taken) {
                if (result != nil) {
                    NSLog(@"[native-transpiler] %@ %.0fKB in %.2fs (web)", src.lastPathComponent,
                          code.length / 1024.0, -[start timeIntervalSinceNow]);
                }
                return result;
            }
            // None free. Wait for workers still starting up; otherwise (all busy
            // or gone) use a JSContext rather than queueing behind them.
            if (!loading || -[start timeIntervalSinceNow] > kWebWorkerStartupWait) {
                return nil;
            }
            [NSThread sleepForTimeInterval:0.1];
        }
    }
    return nil;
}

#pragma mark - JavaScriptCore

- (nullable JSContext *)makeContext:(NSString **)error {
    if (self.transpilerSource.length == 0) {
        *error = @"legacy-transpiler.js is missing";
        return nil;
    }
    // Its own virtual machine, so two transpiles do not take turns on one lock.
    JSContext *context = [[JSContext alloc] initWithVirtualMachine:[[JSVirtualMachine alloc] init]];
    context.name = @"IIIANCLI transpiler";
    [context evaluateScript:@"var console = { log: function(){}, warn: function(){}, error: function(){} };"];
    [context evaluateScript:self.transpilerSource];
    if (context.exception) {
        *error = [NSString stringWithFormat:@"Transpiler failed to load: %@", context.exception];
        return nil;
    }
    [context[@"LegacyTranspiler"] invokeMethod:@"init" withArguments:@[@{
        @"BASE_URL": self.baseURL,
        @"minify": @YES,
        @"target": @{ @"platform": @"iOS", @"version": self.iOSVersion },
    }]];
    if (context.exception) {
        *error = [NSString stringWithFormat:@"Transpiler init failed: %@", context.exception];
        return nil;
    }
    return context;
}

/// Runs on a work queue thread.
- (nullable NSString *)transpile:(NSString *)src code:(NSString *)code error:(NSString **)error {
    NSInteger generation = self.sourceGeneration;
    JSContext *context = nil;
    @synchronized (self.idleContexts) {
        context = self.idleContexts.lastObject;
        if (context != nil) {
            [self.idleContexts removeLastObject];
        }
    }
    NSString *failure = nil;
    if (context == nil) {
        context = [self makeContext:&failure];
        if (context == nil) {
            *error = failure;
            return nil;
        }
    }

    NSString *result = nil;
    NSDate *start = [NSDate date];
    @autoreleasepool {
        context.exception = nil;
        JSValue *value = [context[@"LegacyTranspiler"] invokeMethod:@"transpile" withArguments:@[src, code]];
        if (context.exception) {
            failure = [context.exception toString];
            context.exception = nil;
        } else {
            result = [value toString];
        }
    }
    // The AST is garbage now; free it before this context parses the next module.
    JSGarbageCollect(context.JSGlobalContextRef);
    NSLog(@"[native-transpiler] %@ %.0fKB in %.2fs", src.lastPathComponent,
          code.length / 1024.0, -[start timeIntervalSinceNow]);

    // A context made from a transpiler that has since been replaced is dropped.
    if (generation == self.sourceGeneration) {
        @synchronized (self.idleContexts) {
            [self.idleContexts addObject:context];
        }
    }
    if (failure != nil) {
        *error = failure;
    }
    return result;
}

@end
