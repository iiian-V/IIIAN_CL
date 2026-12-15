//
//  NativeTranspiler.h
//  ClaudeLegacy
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, NativeModuleSource) {
    NativeModuleSourceCache,
    NativeModuleSourceCompiled,
};

/// Downloads and transpiles claude.ai modules in the app, off the web view's
/// main thread: transpiling hundreds of modules inside the page froze it for
/// hundreds of milliseconds at a time. Hidden web views (or, as a fallback,
/// JavaScriptCore contexts) work in parallel and every result is cached on disk, keyed by the module URL (the
/// URLs carry content hashes) and the transpiler build.
///
/// Modules the page will need later can be prefetched: they are compiled at low
/// priority once -startPrefetching is called, so opening a chat finds them in
/// the cache. A module the page asks for jumps ahead of every prefetch.
@interface NativeTranspiler : NSObject

- (instancetype)initWithBaseURL:(NSString *)baseURL iOSVersion:(NSString *)iOSVersion;

/// Starts hidden web views that transpile with JIT, 10-20x faster than the
/// JavaScriptCore contexts apps get (no JIT there). They sit behind everything in
/// `view` so WebKit keeps their processes running. Until they are up, or if they
/// fail, transpiling falls back to the contexts. Main thread only.
- (void)attachWebWorkersToView:(UIView *)view;

/// Switches to another legacy-transpiler.js (a newer download): a fresh cache,
/// fresh JSContexts and reloaded web workers. Main thread only.
- (void)reloadTranspilerSource:(NSString *)source;

/// Results are delivered on the main queue.
/// `code` is the transpiled module, or nil with `error` set.
/// `needsPageFetch` is YES when the module could not be downloaded natively: the
/// page should fetch it and hand the source back through `sourceCode`.
- (void)loadModule:(NSString *)src
         userAgent:(nullable NSString *)userAgent
        sourceCode:(nullable NSString *)sourceCode
        completion:(void (^)(NSString *_Nullable code,
                             NativeModuleSource source,
                             BOOL needsPageFetch,
                             NSString *_Nullable error))completion;

/// Remembers a module to compile ahead of time. Nothing runs before
/// -startPrefetching.
- (void)prefetchModule:(NSString *)src userAgent:(nullable NSString *)userAgent;

/// Starts compiling the remembered modules, and any prefetched from now on.
- (void)startPrefetching;

/// Number of modules compiled ahead of time so far, for diagnostics.
@property (atomic, readonly) NSInteger prefetchedCount;

@end

NS_ASSUME_NONNULL_END
