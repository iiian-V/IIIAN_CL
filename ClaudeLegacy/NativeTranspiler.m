//
//  NativeTranspiler.m
//  ClaudeLegacy
//

#import "NativeTranspiler.h"

#import <CommonCrypto/CommonDigest.h>
#import <JavaScriptCore/JavaScriptCore.h>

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

@interface NativeTranspiler ()

@property (nonatomic, copy) NSString *baseURL;
@property (nonatomic, copy) NSString *iOSVersion;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) NSURLSession *session;

// Only touched on `queue`.
@property (nonatomic, strong, nullable) JSContext *context;
@property (nonatomic, copy, nullable) NSString *transpilerSource;
@property (nonatomic, copy, nullable) NSString *cacheDirectory;

@end

@implementation NativeTranspiler

- (instancetype)initWithBaseURL:(NSString *)baseURL iOSVersion:(NSString *)iOSVersion {
    self = [super init];
    if (self) {
        _baseURL = [baseURL copy];
        _iOSVersion = [iOSVersion copy];
        _queue = dispatch_queue_create("iiiancli.transpiler", DISPATCH_QUEUE_SERIAL);
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.HTTPShouldSetCookies = NO;
        config.requestCachePolicy = NSURLRequestUseProtocolCachePolicy;
        _session = [NSURLSession sessionWithConfiguration:config];
    }
    return self;
}

#pragma mark - Setup (on queue)

- (NSString *)loadTranspilerSource {
    if (self.transpilerSource == nil) {
        NSURL *url = [NSBundle.mainBundle URLForResource:@"legacy-transpiler" withExtension:@"js"];
        self.transpilerSource = url
            ? [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil]
            : nil;
    }
    return self.transpilerSource;
}

/// One directory per transpiler build and iOS version: a change to either can
/// change the output, so old results must not be reused.
- (nullable NSString *)ensureCacheDirectory {
    if (self.cacheDirectory != nil) {
        return self.cacheDirectory;
    }
    NSString *source = [self loadTranspilerSource];
    if (source.length == 0) {
        return nil;
    }
    NSString *key = [SHA256Hex([NSString stringWithFormat:@"%@|%@|minify", source, self.iOSVersion])
                     substringToIndex:16];
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *root = [caches stringByAppendingPathComponent:@"transpiled"];
    NSString *dir = [root stringByAppendingPathComponent:key];

    NSFileManager *fm = NSFileManager.defaultManager;
    // Drop results of older transpiler builds.
    for (NSString *item in [fm contentsOfDirectoryAtPath:root error:nil] ?: @[]) {
        if (![item isEqualToString:key]) {
            [fm removeItemAtPath:[root stringByAppendingPathComponent:item] error:nil];
        }
    }
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    self.cacheDirectory = dir;
    return dir;
}

- (nullable NSString *)cachePathForModule:(NSString *)src {
    NSString *dir = [self ensureCacheDirectory];
    return dir ? [dir stringByAppendingPathComponent:[SHA256Hex(src) stringByAppendingString:@".js"]] : nil;
}

- (nullable JSContext *)ensureContext:(NSString **)error {
    if (self.context != nil) {
        return self.context;
    }
    NSString *source = [self loadTranspilerSource];
    if (source.length == 0) {
        *error = @"legacy-transpiler.js is missing from the app bundle";
        return nil;
    }

    JSContext *context = [[JSContext alloc] init];
    context.name = @"IIIANCLI transpiler";
    // The transpiler logs through console in a few places; give it a silent one.
    [context evaluateScript:@"var console = { log: function(){}, warn: function(){}, error: function(){} };"];
    [context evaluateScript:source];
    if (context.exception) {
        *error = [NSString stringWithFormat:@"Transpiler failed to load: %@", context.exception];
        return nil;
    }

    JSValue *transpiler = context[@"LegacyTranspiler"];
    [transpiler invokeMethod:@"init" withArguments:@[@{
        @"BASE_URL": self.baseURL,
        @"minify": @YES,
        @"target": @{ @"platform": @"iOS", @"version": self.iOSVersion },
    }]];
    if (context.exception) {
        *error = [NSString stringWithFormat:@"Transpiler init failed: %@", context.exception];
        return nil;
    }

    self.context = context;
    return context;
}

#pragma mark - Loading

- (void)loadModule:(NSString *)src
         userAgent:(NSString *)userAgent
        sourceCode:(NSString *)sourceCode
        completion:(void (^)(NSString *, NativeModuleSource, BOOL, NSString *))completion {
    void (^finish)(NSString *, NativeModuleSource, BOOL, NSString *) =
        ^(NSString *code, NativeModuleSource source, BOOL needsPageFetch, NSString *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(code, source, needsPageFetch, error);
            });
        };

    dispatch_async(self.queue, ^{
        NSString *cachePath = [self cachePathForModule:src];
        if (cachePath && [NSFileManager.defaultManager fileExistsAtPath:cachePath]) {
            NSString *cached = [NSString stringWithContentsOfFile:cachePath encoding:NSUTF8StringEncoding error:nil];
            if (cached.length > 0) {
                finish(cached, NativeModuleSourceCache, NO, nil);
                return;
            }
        }

        if (sourceCode != nil) {
            [self transpileModule:src code:sourceCode cachePath:cachePath finish:finish];
            return;
        }

        [self downloadModule:src userAgent:userAgent completion:^(NSString *downloaded) {
            if (downloaded == nil) {
                finish(nil, NativeModuleSourceCompiled, YES, nil);
                return;
            }
            dispatch_async(self.queue, ^{
                [self transpileModule:src code:downloaded cachePath:cachePath finish:finish];
            });
        }];
    });
}

- (void)downloadModule:(NSString *)src
             userAgent:(NSString *)userAgent
            completion:(void (^)(NSString *_Nullable code))completion {
    NSURL *url = [NSURL URLWithString:src];
    if (url == nil) {
        completion(nil);
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = 60;
    if (userAgent.length > 0) {
        [request setValue:userAgent forHTTPHeaderField:@"User-Agent"];
    }
    [request setValue:@"https://claude.ai" forHTTPHeaderField:@"Origin"];
    [request setValue:@"https://claude.ai/" forHTTPHeaderField:@"Referer"];

    [[self.session dataTaskWithRequest:request
                     completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class]
            ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (error || status < 200 || status >= 300 || data.length == 0) {
            NSLog(@"[native-transpiler] download failed %@ (%ld) %@", src, (long)status, error);
            completion(nil);
            return;
        }
        completion([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
    }] resume];
}

/// Runs on `queue`.
- (void)transpileModule:(NSString *)src
                   code:(NSString *)code
              cachePath:(NSString *)cachePath
                 finish:(void (^)(NSString *, NativeModuleSource, BOOL, NSString *))finish {
    NSString *error = nil;
    NSString *result = nil;

    @autoreleasepool {
        JSContext *context = [self ensureContext:&error];
        if (context != nil) {
            context.exception = nil;
            NSDate *start = [NSDate date];
            JSValue *value = [context[@"LegacyTranspiler"] invokeMethod:@"transpile"
                                                          withArguments:@[src, code]];
            if (context.exception) {
                error = [context.exception toString];
                context.exception = nil;
            } else {
                result = [value toString];
            }
            NSLog(@"[native-transpiler] %@ in %.1fs", src.lastPathComponent,
                  -[start timeIntervalSinceNow]);
        }
    }
    // The AST is garbage now; free it before the next module is parsed.
    if (self.context != nil) {
        JSGarbageCollect(self.context.JSGlobalContextRef);
    }

    if (result.length > 0 && cachePath != nil) {
        [result writeToFile:cachePath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    finish(result, NativeModuleSourceCompiled, NO, error);
}

@end
