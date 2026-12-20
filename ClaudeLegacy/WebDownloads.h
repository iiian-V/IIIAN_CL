//
//  WebDownloads.h
//  ClaudeLegacy
//

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Files a chat, an artifact or Claude Code asks to download: `<a download>` links (blob: URLs included)
/// and responses the web view cannot show or that are sent as attachments.
/// Each file is saved to a temporary folder and handed to the share sheet,
/// where it can be saved to Files or Photos or sent to another app.
API_AVAILABLE(ios(14.5))
@interface WebDownloads : NSObject <WKDownloadDelegate>

- (instancetype)initWithPresenter:(UIViewController *)presenter;

/// Whether a navigation should become a download instead of loading. Only
/// while `page`, the web view's current page, is a chat, an artifact or
/// Claude Code.
+ (BOOL)shouldDownloadAction:(WKNavigationAction *)action onPage:(nullable NSURL *)page;
+ (BOOL)shouldDownloadResponse:(WKNavigationResponse *)response onPage:(nullable NSURL *)page;

/// Takes over a download the web view started.
- (void)track:(WKDownload *)download;

@end

NS_ASSUME_NONNULL_END
