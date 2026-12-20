//
//  WebDownloads.h
//  ClaudeLegacy
//

#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Files the page asks to download: `<a download>` links (blob: URLs included)
/// and responses the web view cannot show or that are sent as attachments.
/// Each file is saved to a temporary folder and handed to the share sheet,
/// where it can be saved to Files or Photos or sent to another app.
API_AVAILABLE(ios(14.5))
@interface WebDownloads : NSObject <WKDownloadDelegate>

- (instancetype)initWithPresenter:(UIViewController *)presenter;

/// Whether a navigation should become a download instead of loading.
+ (BOOL)shouldDownloadAction:(WKNavigationAction *)action;
+ (BOOL)shouldDownloadResponse:(WKNavigationResponse *)response;

/// Takes over a download the web view started.
- (void)track:(WKDownload *)download;

@end

NS_ASSUME_NONNULL_END
