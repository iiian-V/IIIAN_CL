//
//  TranspilerUpdater.m
//  ClaudeLegacy
//

#import "TranspilerUpdater.h"

#import <CommonCrypto/CommonDigest.h>
#import <Security/Security.h>

static NSString *const kManifestURL =
    @"https://raw.githubusercontent.com/iiian-V/IIIAN_CL/main/remote/transpiler.json";
static NSString *const kSourceURL =
    @"https://raw.githubusercontent.com/iiian-V/IIIAN_CL/main/remote/legacy-transpiler.js";

/// X9.63 public key (uncompressed P-256 point) matching the private key that
/// tools/publish-transpiler.py signs with.
static NSString *const kTranspilerPublicKey =
    @"BBmn0pga1z8t7z5gMB0XX70c+7aNDhr3XYbCrND7yUdRwyOIhXxwzIFkgxbkPv5bpy3NXc+yWpLV1PwbYdSdj54=";

static const NSTimeInterval kRequestTimeout = 20;

static NSString *SHA256HexOfData(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

/// The revision a transpiler file names in its first line, or 0.
static NSInteger RevisionInSource(NSString *source) {
    static NSString *const prefix = @"// iiiancli-transpiler-revision: ";
    if (![source hasPrefix:prefix]) {
        return 0;
    }
    NSRange end = [source rangeOfString:@"\n"];
    if (end.location == NSNotFound || end.location <= prefix.length) {
        return 0;
    }
    return [[source substringWithRange:NSMakeRange(prefix.length, end.location - prefix.length)] integerValue];
}

/// Same message as tools/publish-transpiler.py signs.
static BOOL SignatureIsValid(NSInteger revision, NSString *sha256, NSString *signatureBase64) {
    NSData *signature = [[NSData alloc] initWithBase64EncodedString:signatureBase64 ?: @"" options:0];
    NSData *keyData = [[NSData alloc] initWithBase64EncodedString:kTranspilerPublicKey options:0];
    if (signature.length == 0 || keyData.length == 0 || sha256.length != 64) {
        return NO;
    }
    NSDictionary *attributes = @{
        (id)kSecAttrKeyType: (id)kSecAttrKeyTypeECSECPrimeRandom,
        (id)kSecAttrKeyClass: (id)kSecAttrKeyClassPublic,
        (id)kSecAttrKeySizeInBits: @256,
    };
    CFErrorRef error = NULL;
    SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)keyData, (__bridge CFDictionaryRef)attributes, &error);
    if (key == NULL) {
        if (error) CFRelease(error);
        return NO;
    }
    NSData *message = [[NSString stringWithFormat:@"iiiancli-transpiler\n%ld\n%@", (long)revision, sha256]
                       dataUsingEncoding:NSUTF8StringEncoding];
    BOOL valid = SecKeyVerifySignature(key, kSecKeyAlgorithmECDSASignatureMessageX962SHA256,
                                       (__bridge CFDataRef)message, (__bridge CFDataRef)signature, &error);
    if (error) CFRelease(error);
    CFRelease(key);
    return valid;
}

/// A manifest and file that belong together and carry a valid signature.
static BOOL DownloadIsValid(NSDictionary *manifest, NSData *data, NSString **source) {
    NSInteger revision = [manifest[@"revision"] isKindOfClass:NSNumber.class] ? [manifest[@"revision"] integerValue] : 0;
    NSString *sha256 = [manifest[@"sha256"] isKindOfClass:NSString.class] ? manifest[@"sha256"] : nil;
    NSString *signature = [manifest[@"signature"] isKindOfClass:NSString.class] ? manifest[@"signature"] : nil;
    if (revision <= 0 || data.length == 0 || ![SHA256HexOfData(data) isEqualToString:sha256 ?: @""]) {
        return NO;
    }
    if (!SignatureIsValid(revision, sha256, signature)) {
        return NO;
    }
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text == nil || RevisionInSource(text) != revision) {
        return NO;
    }
    *source = text;
    return YES;
}

@interface TranspilerUpdater ()
@property (nonatomic, copy, nullable) NSString *source;
@property (nonatomic, assign) NSInteger revision;
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, copy) NSString *directory;
/// Completions of the check in flight; nil when none is running. Main queue only.
@property (nonatomic, strong, nullable) NSMutableArray *waiting;
@end

@implementation TranspilerUpdater

+ (instancetype)shared {
    static TranspilerUpdater *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [[TranspilerUpdater alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        config.timeoutIntervalForRequest = kRequestTimeout;
        _session = [NSURLSession sessionWithConfiguration:config];

        NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
        _directory = [support stringByAppendingPathComponent:@"transpiler"];

        NSURL *bundled = [NSBundle.mainBundle URLForResource:@"legacy-transpiler" withExtension:@"js"];
        _source = bundled ? [NSString stringWithContentsOfURL:bundled encoding:NSUTF8StringEncoding error:nil] : nil;
        _revision = RevisionInSource(_source ?: @"");
        [self loadStoredDownload];
    }
    return self;
}

- (NSString *)manifestPath {
    return [self.directory stringByAppendingPathComponent:@"transpiler.json"];
}

- (NSString *)sourcePath {
    return [self.directory stringByAppendingPathComponent:@"legacy-transpiler.js"];
}

/// A download from an earlier launch, checked again; dropped once the app ships
/// the same revision or a newer one.
- (void)loadStoredDownload {
    NSData *manifestData = [NSData dataWithContentsOfFile:[self manifestPath]];
    NSData *data = [NSData dataWithContentsOfFile:[self sourcePath]];
    if (manifestData == nil || data == nil) {
        return;
    }
    NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:nil];
    NSString *text = nil;
    if ([manifest isKindOfClass:NSDictionary.class] && DownloadIsValid(manifest, data, &text) &&
        [manifest[@"revision"] integerValue] > self.revision) {
        self.source = text;
        self.revision = [manifest[@"revision"] integerValue];
        NSLog(@"[transpiler-update] using downloaded revision %ld", (long)self.revision);
        return;
    }
    [NSFileManager.defaultManager removeItemAtPath:self.directory error:nil];
}

- (NSString *)currentSource {
    @synchronized (self) {
        return self.source;
    }
}

- (NSInteger)currentRevision {
    @synchronized (self) {
        return self.revision;
    }
}

- (NSURLRequest *)requestFor:(NSString *)url {
    // raw.githubusercontent.com caches for minutes; a fresh query skips that.
    NSString *fresh = [NSString stringWithFormat:@"%@?t=%.0f", url, [[NSDate date] timeIntervalSince1970]];
    return [NSURLRequest requestWithURL:[NSURL URLWithString:fresh]
                            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                        timeoutInterval:kRequestTimeout];
}

- (void)checkForUpdate:(void (^)(TranspilerUpdateResult, NSString *))completion {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.waiting != nil) {
            [self.waiting addObject:[completion copy]];
            return;
        }
        self.waiting = [NSMutableArray arrayWithObject:[completion copy]];
        [self fetchManifest];
    });
}

- (void)finish:(TranspilerUpdateResult)result detail:(nullable NSString *)detail {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSLog(@"[transpiler-update] %ld %@ (revision %ld)", (long)result, detail ?: @"", (long)self.currentRevision);
        NSArray *waiting = self.waiting;
        self.waiting = nil;
        for (void (^completion)(TranspilerUpdateResult, NSString *) in waiting) {
            completion(result, detail);
        }
    });
}

- (void)fetchManifest {
    [[self.session dataTaskWithRequest:[self requestFor:kManifestURL]
                     completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        if (data == nil || status != 200) {
            [self finish:TranspilerUpdateResultFailed
                  detail:error.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status]];
            return;
        }
        NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![manifest isKindOfClass:NSDictionary.class] || ![manifest[@"revision"] isKindOfClass:NSNumber.class]) {
            [self finish:TranspilerUpdateResultFailed detail:@"unreadable transpiler.json"];
            return;
        }
        NSInteger revision = [manifest[@"revision"] integerValue];
        if (revision <= self.currentRevision) {
            [self finish:TranspilerUpdateResultUpToDate detail:nil];
            return;
        }
        // Refuse before downloading anything an unsigned manifest points at.
        if (!SignatureIsValid(revision, manifest[@"sha256"], manifest[@"signature"])) {
            [self finish:TranspilerUpdateResultFailed detail:@"transpiler.json signature does not verify"];
            return;
        }
        [self fetchSourceFor:manifest manifestData:data];
    }] resume];
}

- (void)fetchSourceFor:(NSDictionary *)manifest manifestData:(NSData *)manifestData {
    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:[self requestFor:kSourceURL]
                     completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        NSString *text = nil;
        if (data == nil || status != 200) {
            [self finish:TranspilerUpdateResultFailed
                  detail:error.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status]];
            return;
        }
        if (!DownloadIsValid(manifest, data, &text)) {
            // Usually the CDN still serving the previous file for a few minutes.
            [self finish:TranspilerUpdateResultFailed detail:@"legacy-transpiler.js does not match transpiler.json"];
            return;
        }
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:self.directory withIntermediateDirectories:YES attributes:nil error:nil];
        if (![data writeToFile:[self sourcePath] atomically:YES] ||
            ![manifestData writeToFile:[self manifestPath] atomically:YES]) {
            [self finish:TranspilerUpdateResultFailed detail:@"could not save the download"];
            return;
        }
        @synchronized (self) {
            self.source = text;
            self.revision = [manifest[@"revision"] integerValue];
        }
        [self finish:TranspilerUpdateResultUpdated detail:nil];
    }];
    NSInteger from = self.currentRevision;
    NSInteger to = [manifest[@"revision"] integerValue];
    NSProgress *progress = task.progress;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.downloadStarted) {
            self.downloadStarted(from, to, progress);
        }
    });
    [task resume];
}

@end
