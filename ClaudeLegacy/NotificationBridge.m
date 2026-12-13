//
//  NotificationBridge.m
//  ClaudeLegacy
//

#import "NotificationBridge.h"

static NSString *const kHandlerName = @"notify";
static NSString *const kPermissionKey = @"NotificationPermission";
static NSString *const kClaudeOrigin = @"https://claude.ai";
static NSString *const kCategoryReply = @"reply";
static NSString *const kCategoryPage = @"page";

/// Longest stretch of reply text shown in a notification.
static const NSUInteger kMaxBodyLength = 180;

@interface NotificationBridge ()

@property (nonatomic, weak, nullable) WKWebView *webView;
/// Conversations with a reply streaming in right now.
@property (nonatomic, strong) NSMutableSet<NSString *> *activeReplies;
@property (nonatomic, assign) UIBackgroundTaskIdentifier backgroundTask;
/// A tapped notification's conversation path, opened once the page is there.
@property (nonatomic, copy, nullable) NSString *pendingPath;
@property (nonatomic, assign) BOOL askedForPermission;

@end

@implementation NotificationBridge

+ (instancetype)shared {
    static NotificationBridge *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [[NotificationBridge alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _activeReplies = [NSMutableSet set];
        _backgroundTask = UIBackgroundTaskInvalid;
        UNUserNotificationCenter.currentNotificationCenter.delegate = self;

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(appDidEnterBackground)
                       name:UIApplicationDidEnterBackgroundNotification object:nil];
        [center addObserver:self selector:@selector(appWillEnterForeground)
                       name:UIApplicationWillEnterForegroundNotification object:nil];
        [self refreshPermission];
    }
    return self;
}

#pragma mark - Web view

- (void)attachToWebView:(WKWebView *)webView {
    self.webView = webView;
    WKUserContentController *controller = webView.configuration.userContentController;
    [controller removeScriptMessageHandlerForName:kHandlerName];
    [controller addScriptMessageHandler:self name:kHandlerName];
}

- (NSString *)storedPermission {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kPermissionKey] ?: @"default";
}

- (WKUserScript *)permissionUserScript {
    NSString *source = [NSString stringWithFormat:@"window.__iiianNotificationPermission='%@';",
                        [self storedPermission]];
    return [[WKUserScript alloc] initWithSource:source
                                  injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                               forMainFrameOnly:YES];
}

- (void)pageDidFinishLoading {
    [self pushPermissionToPage];
    NSString *path = self.pendingPath;
    if (path != nil) {
        self.pendingPath = nil;
        [self openPath:path];
    }
}

- (void)pushPermissionToPage {
    NSString *js = [NSString stringWithFormat:
                    @"window.__iiianNotificationPermissionChanged&&window.__iiianNotificationPermissionChanged('%@');0",
                    [self storedPermission]];
    [self.webView evaluateJavaScript:js completionHandler:nil];
}

/// Opens a claude.ai path in the web view, unless it is already showing it.
- (void)openPath:(NSString *)path {
    WKWebView *webView = self.webView;
    if (webView == nil || ![path hasPrefix:@"/"]) {
        self.pendingPath = path;
        return;
    }
    if ([webView.URL.host isEqualToString:@"claude.ai"] && [webView.URL.path isEqualToString:path]) {
        return;
    }
    NSURL *url = [NSURL URLWithString:[kClaudeOrigin stringByAppendingString:path]];
    if (url != nil) {
        [webView loadRequest:[NSURLRequest requestWithURL:url]];
    }
}

#pragma mark - Permission

- (void)refreshPermission {
    [UNUserNotificationCenter.currentNotificationCenter getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
        NSString *state = @"default";
        switch (settings.authorizationStatus) {
            case UNAuthorizationStatusNotDetermined:
                state = @"default";
                break;
            case UNAuthorizationStatusDenied:
                state = @"denied";
                break;
            default:
                state = @"granted";
                break;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            [[NSUserDefaults standardUserDefaults] setObject:state forKey:kPermissionKey];
            [self pushPermissionToPage];
        });
    }];
}

/// Asks once, and only while the app is on screen.
- (void)requestPermissionThen:(nullable void (^)(void))done {
    UNAuthorizationOptions options = UNAuthorizationOptionAlert | UNAuthorizationOptionSound | UNAuthorizationOptionBadge;
    [UNUserNotificationCenter.currentNotificationCenter requestAuthorizationWithOptions:options
                                                                     completionHandler:^(BOOL granted, NSError *error) {
        [self refreshPermission];
        if (done) {
            dispatch_async(dispatch_get_main_queue(), done);
        }
    }];
}

- (void)askForPermissionIfUndecided {
    if (self.askedForPermission || ![[self storedPermission] isEqualToString:@"default"] ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        return;
    }
    self.askedForPermission = YES;
    [self requestPermissionThen:nil];
}

#pragma mark - Messages from the page

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.body isKindOfClass:NSDictionary.class]) {
        return;
    }
    NSDictionary *body = message.body;
    NSString *event = [body[@"event"] isKindOfClass:NSString.class] ? body[@"event"] : @"";

    if ([event isEqualToString:@"reply-started"]) {
        NSString *conversation = [self stringIn:body key:@"conversation"];
        if (conversation.length > 0) {
            [self.activeReplies addObject:conversation];
        }
        // The first message sent is a good moment to ask.
        [self askForPermissionIfUndecided];
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) {
            [self beginBackgroundTime];
        }
    } else if ([event isEqualToString:@"reply-finished"]) {
        [self replyFinished:body];
    } else if ([event isEqualToString:@"show"]) {
        [self showPageNotification:body];
    } else if ([event isEqualToString:@"close"]) {
        NSString *identifier = [NSString stringWithFormat:@"page-%@", body[@"id"]];
        [UNUserNotificationCenter.currentNotificationCenter removeDeliveredNotificationsWithIdentifiers:@[identifier]];
    } else if ([event isEqualToString:@"request-permission"]) {
        if ([[self storedPermission] isEqualToString:@"default"]) {
            self.askedForPermission = YES;
            [self requestPermissionThen:nil];
        } else {
            [self pushPermissionToPage];
        }
    }
}

- (NSString *)stringIn:(NSDictionary *)body key:(NSString *)key {
    id value = body[key];
    return [value isKindOfClass:NSString.class] ? value : @"";
}

- (void)replyFinished:(NSDictionary *)body {
    NSString *conversation = [self stringIn:body key:@"conversation"];
    [self.activeReplies removeObject:conversation];

    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive && conversation.length > 0) {
        BOOL ok = [body[@"ok"] boolValue];
        NSString *title = [self stringIn:body key:@"title"];
        NSString *text = [[self stringIn:body key:@"text"]
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length > kMaxBodyLength) {
            text = [[text substringToIndex:kMaxBodyLength] stringByAppendingString:@"…"];
        }
        NSString *message = ok
            ? (text.length > 0 ? text : @"답변이 완료됐어요.")
            : @"답변이 중간에 멈췄어요. 앱을 열어 확인해 주세요.";
        [self postNotificationWithIdentifier:[@"reply-" stringByAppendingString:conversation]
                                       title:title.length > 0 ? title : @"Claude"
                                        body:message
                                    category:kCategoryReply
                                    userInfo:@{ @"path": [@"/chat/" stringByAppendingString:conversation] }];
    }
    if (self.activeReplies.count == 0) {
        [self endBackgroundTime];
    }
}

- (void)showPageNotification:(NSDictionary *)body {
    NSString *tag = [self stringIn:body key:@"tag"];
    NSString *identifier = tag.length > 0
        ? [@"page-tag-" stringByAppendingString:tag]
        : [NSString stringWithFormat:@"page-%@", body[@"id"]];
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (body[@"id"] != nil) {
        info[@"id"] = body[@"id"];
    }
    NSString *path = [self stringIn:body key:@"path"];
    if (path.length > 0) {
        info[@"path"] = path;
    }
    NSString *title = [self stringIn:body key:@"title"];
    [self postNotificationWithIdentifier:identifier
                                   title:title.length > 0 ? title : @"Claude"
                                    body:[self stringIn:body key:@"body"]
                                category:kCategoryPage
                                userInfo:info];
}

- (void)postNotificationWithIdentifier:(NSString *)identifier
                                 title:(NSString *)title
                                  body:(NSString *)body
                              category:(NSString *)category
                              userInfo:(NSDictionary *)userInfo {
    UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
    content.title = title;
    content.body = body;
    content.sound = UNNotificationSound.defaultSound;
    content.categoryIdentifier = category;
    content.threadIdentifier = category;
    content.userInfo = userInfo;
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:identifier
                                                                          content:content
                                                                          trigger:nil];
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request withCompletionHandler:^(NSError *error) {
        if (error) {
            NSLog(@"[notifications] could not post %@: %@", identifier, error);
        }
    }];
}

#pragma mark - Background time

- (void)appDidEnterBackground {
    if (self.activeReplies.count > 0) {
        [self beginBackgroundTime];
    }
}

- (void)appWillEnterForeground {
    [self endBackgroundTime];
    [self refreshPermission];
}

/// Asks iOS to keep the app (and so the web view's stream) running a little
/// longer, usually around 30 seconds.
- (void)beginBackgroundTime {
    if (self.backgroundTask != UIBackgroundTaskInvalid) {
        return;
    }
    __weak typeof(self) weakSelf = self;
    self.backgroundTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"Claude reply"
                                                                     expirationHandler:^{
        [weakSelf backgroundTimeExpired];
    }];
}

- (void)backgroundTimeExpired {
    // Out of time with a reply still on its way: say so before being suspended.
    for (NSString *conversation in self.activeReplies) {
        [self postNotificationWithIdentifier:[@"reply-" stringByAppendingString:conversation]
                                       title:@"Claude"
                                        body:@"Claude가 아직 답변하는 중이에요. 앱을 열면 이어서 볼 수 있어요."
                                    category:kCategoryReply
                                    userInfo:@{ @"path": [@"/chat/" stringByAppendingString:conversation] }];
    }
    [self.activeReplies removeAllObjects];
    [self endBackgroundTime];
}

- (void)endBackgroundTime {
    if (self.backgroundTask == UIBackgroundTaskInvalid) {
        return;
    }
    [UIApplication.sharedApplication endBackgroundTask:self.backgroundTask];
    self.backgroundTask = UIBackgroundTaskInvalid;
}

#pragma mark - UNUserNotificationCenterDelegate

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
    // Replies are only posted in the background; the page's own notifications
    // are shown even with the app open, as a browser would.
    UNNotificationPresentationOptions options = UNNotificationPresentationOptionSound;
    if (@available(iOS 14.0, *)) {
        options |= UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList;
    } else {
        options |= UNNotificationPresentationOptionAlert;
    }
    completionHandler(options);
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
didReceiveNotificationResponse:(UNNotificationResponse *)response
         withCompletionHandler:(void (^)(void))completionHandler {
    NSDictionary *info = response.notification.request.content.userInfo;
    dispatch_async(dispatch_get_main_queue(), ^{
        id pageId = info[@"id"];
        if (pageId != nil && self.webView != nil) {
            NSString *js = [NSString stringWithFormat:
                            @"window.__iiianNotificationClicked&&window.__iiianNotificationClicked(%@);0", pageId];
            [self.webView evaluateJavaScript:js completionHandler:nil];
        }
        NSString *path = [info[@"path"] isKindOfClass:NSString.class] ? info[@"path"] : nil;
        if (path != nil && [response.notification.request.content.categoryIdentifier isEqualToString:kCategoryReply]) {
            [self openPath:path];
        }
        completionHandler();
    });
}

@end
