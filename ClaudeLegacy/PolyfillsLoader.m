#import "PolyfillsLoader.h"

@interface PolyfillEntry ()
@property (nonatomic, copy, readwrite) NSString *name;
@property (nonatomic, copy, readwrite) NSString *source;
@property (nonatomic, assign, readwrite) BOOL atDocumentEnd;
@end

@implementation PolyfillEntry
@end

@implementation PolyfillsLoader

+ (BOOL)isIOSVersionOrNewer:(NSInteger)major minor:(NSInteger)minor {
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (version.majorVersion > major) return YES;
    if (version.majorVersion == major && version.minorVersion >= minor) return YES;
    return NO;
}

+ (NSString *)loadJSFromFile:(NSString *)filePath {
    if (![[NSFileManager defaultManager] fileExistsAtPath:filePath]) {
        return nil;
    }
    NSError *error;
    NSString *content = [NSString stringWithContentsOfFile:filePath encoding:NSUTF8StringEncoding error:&error];
    if (error) {
        NSLog(@"PolyfillsLoader: Error reading JS file %@: %@", filePath, error.localizedDescription);
        return nil;
    }
    return content;
}

/// Appends the .js files of one directory, sorted by name.
+ (void)addEntriesFromDirectory:(NSString *)directoryPath
                       relative:(NSString *)relativePath
                  atDocumentEnd:(BOOL)atDocumentEnd
                             to:(NSMutableArray<PolyfillEntry *> *)entries {
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSError *error;
    NSArray *files = [fileManager contentsOfDirectoryAtPath:directoryPath error:&error];
    if (error || files == nil) {
        return;
    }

    NSArray *jsFiles = [[files filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"pathExtension == 'js'"]]
                        sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];

    for (NSString *fileName in jsFiles) {
        NSString *content = [self loadJSFromFile:[directoryPath stringByAppendingPathComponent:fileName]];
        if (!content) continue;
        if ([fileName isEqualToString:@"Navigator.hardwareConcurrency.js"]) {
            NSInteger coreCount = [[NSProcessInfo processInfo] processorCount];
            NSInteger clamped = (coreCount <= 2) ? 2 : (coreCount <= 4) ? 4 : (coreCount <= 6) ? 6 : 8;
            NSString *js = [NSString stringWithFormat:@"window.__injectedHardwareConcurrency__ = %ld;\n", (long)clamped];
            content = [js stringByAppendingString:content];
        }
        PolyfillEntry *entry = [[PolyfillEntry alloc] init];
        entry.name = [relativePath stringByAppendingPathComponent:fileName];
        entry.source = content;
        entry.atDocumentEnd = atDocumentEnd;
        [entries addObject:entry];
    }
}

/// `base` first, then every version directory newer than the running iOS, oldest first.
+ (void)addEntriesFromScriptsDirectory:(NSString *)fullBasePath
                              relative:(NSString *)relativePath
                         atDocumentEnd:(BOOL)atDocumentEnd
                                    to:(NSMutableArray<PolyfillEntry *> *)entries {
    [self addEntriesFromDirectory:[fullBasePath stringByAppendingPathComponent:@"base"]
                         relative:[relativePath stringByAppendingPathComponent:@"base"]
                    atDocumentEnd:atDocumentEnd
                               to:entries];

    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSError *error;
    NSArray *allItems = [fileManager contentsOfDirectoryAtPath:fullBasePath error:&error];
    if (error) return;

    NSMutableArray *versionDirs = [NSMutableArray array];
    NSRegularExpression *versionRegex = [NSRegularExpression regularExpressionWithPattern:@"^\\d+\\.\\d+$" options:0 error:nil];

    for (NSString *item in allItems) {
        NSString *itemPath = [fullBasePath stringByAppendingPathComponent:item];
        BOOL isDirectory;
        if ([fileManager fileExistsAtPath:itemPath isDirectory:&isDirectory] && isDirectory) {
            if ([versionRegex numberOfMatchesInString:item options:0 range:NSMakeRange(0, item.length)] > 0) {
                [versionDirs addObject:item];
            }
        }
    }

    [versionDirs sortUsingComparator:^NSComparisonResult(NSString *v1, NSString *v2) {
        NSArray *c1 = [v1 componentsSeparatedByString:@"."];
        NSArray *c2 = [v2 componentsSeparatedByString:@"."];
        NSInteger major1 = [c1[0] integerValue], major2 = [c2[0] integerValue];
        if (major1 != major2) return major1 < major2 ? NSOrderedAscending : NSOrderedDescending;
        NSInteger minor1 = c1.count > 1 ? [c1[1] integerValue] : 0;
        NSInteger minor2 = c2.count > 1 ? [c2[1] integerValue] : 0;
        if (minor1 != minor2) return minor1 < minor2 ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];

    for (NSString *versionStr in versionDirs) {
        NSArray *components = [versionStr componentsSeparatedByString:@"."];
        NSInteger vMajor = [components[0] integerValue];
        NSInteger vMinor = components.count > 1 ? [components[1] integerValue] : 0;
        if ([self isIOSVersionOrNewer:vMajor minor:vMinor]) continue;

        [self addEntriesFromDirectory:[fullBasePath stringByAppendingPathComponent:versionStr]
                             relative:[relativePath stringByAppendingPathComponent:versionStr]
                        atDocumentEnd:atDocumentEnd
                                   to:entries];
    }
}

+ (NSArray<PolyfillEntry *> *)entries {
    static NSArray<PolyfillEntry *> *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<PolyfillEntry *> *entries = [NSMutableArray array];
        NSString *basePath = [[NSBundle mainBundle] pathForResource:@"Polyfills" ofType:nil];
        if (!basePath) {
            NSLog(@"PolyfillsLoader: Polyfills directory not found in bundle");
        } else {
            // Priority scripts first, then main scripts (both document start), then
            // post scripts (document end).
            [self addEntriesFromScriptsDirectory:[basePath stringByAppendingPathComponent:@"scripts-priority"]
                                        relative:@"scripts-priority" atDocumentEnd:NO to:entries];
            [self addEntriesFromScriptsDirectory:[basePath stringByAppendingPathComponent:@"scripts"]
                                        relative:@"scripts" atDocumentEnd:NO to:entries];
            [self addEntriesFromScriptsDirectory:[basePath stringByAppendingPathComponent:@"scripts-post"]
                                        relative:@"scripts-post" atDocumentEnd:YES to:entries];
        }
        cached = [entries copy];
        NSLog(@"PolyfillsLoader: %lu polyfills apply to this iOS version", (unsigned long)cached.count);
    });
    return cached;
}

+ (void)injectPolyfillsIntoController:(WKUserContentController *)controller {
    [self injectEntries:[self entries] intoController:controller];
}

+ (void)injectEntries:(NSArray<PolyfillEntry *> *)entries
         intoController:(WKUserContentController *)controller {
    NSMutableString *startScripts = [NSMutableString string];
    NSMutableString *endScripts = [NSMutableString string];
    for (PolyfillEntry *entry in entries) {
        NSMutableString *target = entry.atDocumentEnd ? endScripts : startScripts;
        [target appendString:entry.source];
        [target appendString:@"\n"];
    }

    if (startScripts.length > 0) {
        // Separate marker scripts around the polyfills, so the diagnostics can tell
        // whether they parsed and ran to the end: a script that fails to parse
        // never runs any of its own code.
        NSString *trace = @"try{if(window.top===window)window.webkit.messageHandlers.loadingStatus"
                          ".postMessage({stage:'trace',text:%@})}catch(e){}";
        [controller addUserScript:[[WKUserScript alloc]
            initWithSource:[NSString stringWithFormat:trace, @"'polyfills start'"]
             injectionTime:WKUserScriptInjectionTimeAtDocumentStart
          forMainFrameOnly:NO]];

        [startScripts appendString:@"\n;window.__iiianPolyfillsDone = true;\n"];
        [controller addUserScript:[[WKUserScript alloc] initWithSource:[startScripts copy]
                                                         injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                      forMainFrameOnly:NO]];
        NSLog(@"PolyfillsLoader: Injected start scripts (%lu chars)", (unsigned long)startScripts.length);

        [controller addUserScript:[[WKUserScript alloc]
            initWithSource:[NSString stringWithFormat:trace,
                            @"(window.__iiianPolyfillsDone ? 'polyfills ok' : 'polyfills FAILED (threw or did not parse)')"]
             injectionTime:WKUserScriptInjectionTimeAtDocumentStart
          forMainFrameOnly:NO]];
    }

    if (endScripts.length > 0) {
        [controller addUserScript:[[WKUserScript alloc] initWithSource:[endScripts copy]
                                                         injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                      forMainFrameOnly:NO]];
        NSLog(@"PolyfillsLoader: Injected end scripts (%lu chars)", (unsigned long)endScripts.length);
    }
}

@end
