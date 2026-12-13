//
//  NativeTranspiler.h
//  ClaudeLegacy
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, NativeModuleSource) {
    NativeModuleSourceCache,
    NativeModuleSourceCompiled,
};

/// Fetches and transpiles claude.ai modules in the app process instead of the web
/// content process. Parsing a multi-megabyte chunk with acorn builds an AST many
/// times its size; done inside the page, that gets the web process killed on
/// low-memory devices. Here it runs in its own JSContext, one module at a time,
/// and every result is written to disk at once, so a web process crash loses none
/// of the work already done.
@interface NativeTranspiler : NSObject

- (instancetype)initWithBaseURL:(NSString *)baseURL iOSVersion:(NSString *)iOSVersion;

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

@end

NS_ASSUME_NONNULL_END
