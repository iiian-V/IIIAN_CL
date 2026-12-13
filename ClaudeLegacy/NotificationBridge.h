//
//  NotificationBridge.h
//  ClaudeLegacy
//

#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Turns what notifications.js reports from the page into iOS notifications:
/// a finished reply while the app is in the background, and notifications the
/// page raises through window.Notification. Keeps the app running in the
/// background while a reply is still streaming, as long as iOS allows.
///
/// It is the notification center's delegate from launch, so a tap that launches
/// the app is not lost before the web view exists.
@interface NotificationBridge : NSObject <WKScriptMessageHandler, UNUserNotificationCenterDelegate>

+ (instancetype)shared;

/// Registers the "notify" message handler and remembers the web view.
- (void)attachToWebView:(WKWebView *)webView;

/// Sets the page's Notification.permission before notifications.js runs.
- (WKUserScript *)permissionUserScript;

/// The page finished loading: tell it the current permission, and open the
/// conversation of a notification tapped before the page was there.
- (void)pageDidFinishLoading;

@end

NS_ASSUME_NONNULL_END
