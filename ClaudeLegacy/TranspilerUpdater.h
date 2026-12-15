//
//  TranspilerUpdater.h
//  ClaudeLegacy
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, TranspilerUpdateResult) {
    /// A newer revision was downloaded, verified and is now -currentSource.
    TranspilerUpdateResultUpdated,
    /// GitHub has nothing newer than what the app already uses.
    TranspilerUpdateResultUpToDate,
    /// GitHub could not be reached, or what it served did not verify.
    TranspilerUpdateResultFailed,
};

/// Keeps legacy-transpiler.js current without a new app build: claude.ai changes
/// often, and a fix to the transpiler is published to the repository's remote/
/// folder (tools/publish-transpiler.py). A download is used only if its ECDSA
/// signature checks out against the key built into the app and its revision is
/// newer than the bundled one, since the transpiler runs inside the signed-in page.
@interface TranspilerUpdater : NSObject

+ (instancetype)shared;

/// The newest verified transpiler: a download, or the bundled copy.
@property (nonatomic, readonly, nullable) NSString *currentSource;
@property (nonatomic, readonly) NSInteger currentRevision;

/// Called on the main queue when a newer revision starts downloading, with the
/// download's progress, so the app can show it.
@property (nonatomic, copy, nullable) void (^downloadStarted)(NSInteger fromRevision,
                                                              NSInteger toRevision,
                                                              NSProgress *progress);

/// Asks GitHub for a newer revision. Checks in flight are shared. The
/// completion runs on the main queue; `detail` says what went wrong.
- (void)checkForUpdate:(void (^)(TranspilerUpdateResult result, NSString *_Nullable detail))completion;

@end

NS_ASSUME_NONNULL_END
