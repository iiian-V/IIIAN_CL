// Based on https://github.com/PoomSmart/Polyfills/blob/main/Tweak.x

#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

/// One polyfill file that applies to this iOS version.
@interface PolyfillEntry : NSObject
/// Path relative to the Polyfills folder, e.g. "scripts/15.4/Array.prototype.at.js".
@property (nonatomic, copy, readonly) NSString *name;
@property (nonatomic, copy, readonly) NSString *source;
/// Injected at document end rather than document start.
@property (nonatomic, assign, readonly) BOOL atDocumentEnd;
@end

@interface PolyfillsLoader : NSObject

/// Every polyfill that applies to this iOS version, in injection order.
/// Read from disk once and kept.
+ (NSArray<PolyfillEntry *> *)entries;

/// Injects all polyfills.
+ (void)injectPolyfillsIntoController:(WKUserContentController *)controller;

/// Injects only the given entries, keeping their order. Used to find a polyfill
/// that breaks the page.
+ (void)injectEntries:(NSArray<PolyfillEntry *> *)entries
         intoController:(WKUserContentController *)controller;

+ (BOOL)isIOSVersionOrNewer:(NSInteger)major minor:(NSInteger)minor;

@end

NS_ASSUME_NONNULL_END
