//
//  WebDownloads.m
//  ClaudeLegacy
//

#import "WebDownloads.h"

@interface WebDownloads ()
@property (nonatomic, weak) UIViewController *presenter;
/// Downloads in progress. WebKit does not keep them alive for us.
@property (nonatomic, strong) NSMutableSet<WKDownload *> *active;
/// Where each download is being written.
@property (nonatomic, strong) NSMapTable<WKDownload *, NSURL *> *destinations;
@end

@implementation WebDownloads

- (instancetype)initWithPresenter:(UIViewController *)presenter {
    if ((self = [super init])) {
        _presenter = presenter;
        _active = [NSMutableSet set];
        _destinations = [NSMapTable weakToStrongObjectsMapTable];
        // Files left over from an earlier launch.
        [NSFileManager.defaultManager removeItemAtURL:[self downloadsRoot] error:nil];
    }
    return self;
}

- (NSURL *)downloadsRoot {
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"Downloads"]
                      isDirectory:YES];
}

/// Downloads come only from a chat, an artifact made in one, or Claude Code
/// (its project folders included; "epitaxy" is Claude Code's own name).
/// Anywhere else, sign-in above all, every page loads as usual.
+ (BOOL)allowsDownloadsOnPage:(nullable NSURL *)page {
    if (![page.host.lowercaseString isEqualToString:@"claude.ai"]) {
        return NO;
    }
    NSString *path = page.path ?: @"";
    for (NSString *prefix in @[@"/chat/", @"/artifact/", @"/artifacts/", @"/public/artifacts/"]) {
        if ([path hasPrefix:prefix]) {
            return YES;
        }
    }
    for (NSString *section in @[@"/code", @"/epitaxy"]) {
        if ([path isEqualToString:section] || [path hasPrefix:[section stringByAppendingString:@"/"]]) {
            return YES;
        }
    }
    return NO;
}

+ (BOOL)shouldDownloadAction:(WKNavigationAction *)action onPage:(NSURL *)page {
    return [self allowsDownloadsOnPage:page] && action.shouldPerformDownload;
}

+ (BOOL)shouldDownloadResponse:(WKNavigationResponse *)response onPage:(NSURL *)page {
    if (![self allowsDownloadsOnPage:page]) {
        return NO;
    }
    if (!response.canShowMIMEType) {
        return YES;
    }
    if ([response.response isKindOfClass:NSHTTPURLResponse.class]) {
        NSString *disposition = [(NSHTTPURLResponse *)response.response valueForHTTPHeaderField:@"Content-Disposition"];
        NSString *kind = [[disposition componentsSeparatedByString:@";"].firstObject
                          stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].lowercaseString;
        // No header at all is the usual case: kind is nil then, and must not match.
        if ([kind isEqualToString:@"attachment"]) {
            return YES;
        }
    }
    return NO;
}

- (void)track:(WKDownload *)download {
    download.delegate = self;
    [self.active addObject:download];
}

/// A name that is safe as a single path component.
- (NSString *)fileNameFrom:(NSString *)suggested {
    NSString *name = [suggested stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    name = [name stringByReplacingOccurrencesOfString:@":" withString:@"_"];
    name = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (name.length == 0 || [name isEqualToString:@"."] || [name isEqualToString:@".."]) {
        name = @"download";
    }
    return name;
}

#pragma mark - WKDownloadDelegate

- (void)download:(WKDownload *)download
    decideDestinationUsingResponse:(NSURLResponse *)response
                 suggestedFilename:(NSString *)suggestedFilename
                 completionHandler:(void (^)(NSURL * _Nullable))completionHandler {
    // A folder per download, so two files with the same name never collide.
    NSURL *folder = [[self downloadsRoot] URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    NSError *error = nil;
    if (![NSFileManager.defaultManager createDirectoryAtURL:folder
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:&error]) {
        NSLog(@"[download] could not create %@: %@", folder.path, error);
        completionHandler(nil);
        return;
    }
    NSURL *destination = [folder URLByAppendingPathComponent:[self fileNameFrom:suggestedFilename]];
    [self.destinations setObject:destination forKey:download];
    NSLog(@"[download] %@ -> %@", download.originalRequest.URL.scheme, destination.lastPathComponent);
    completionHandler(destination);
}

- (void)downloadDidFinish:(WKDownload *)download {
    NSURL *file = [self.destinations objectForKey:download];
    [self.destinations removeObjectForKey:download];
    [self.active removeObject:download];
    if (file == nil) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self shareFile:file];
    });
}

- (void)download:(WKDownload *)download didFailWithError:(NSError *)error resumeData:(NSData *)resumeData {
    NSURL *file = [self.destinations objectForKey:download];
    [self.destinations removeObjectForKey:download];
    [self.active removeObject:download];
    if (file != nil) {
        [NSFileManager.defaultManager removeItemAtURL:file.URLByDeletingLastPathComponent error:nil];
    }
    NSLog(@"[download] failed: %@", error);
    if (error.code == NSURLErrorCancelled) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:@"다운로드하지 못했어요"
                                                message:error.localizedDescription
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"확인" style:UIAlertActionStyleCancel handler:nil]];
        [[self topPresenter] presentViewController:alert animated:YES completion:nil];
    });
}

#pragma mark - Presenting

/// The view controller on top, so the sheet also opens over an alert or menu.
- (UIViewController *)topPresenter {
    UIViewController *top = self.presenter;
    while (top.presentedViewController != nil && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

- (void)shareFile:(NSURL *)file {
    UIViewController *presenter = [self topPresenter];
    if (presenter == nil) {
        [NSFileManager.defaultManager removeItemAtURL:file.URLByDeletingLastPathComponent error:nil];
        return;
    }
    UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[file]
                                                                        applicationActivities:nil];
    sheet.completionWithItemsHandler = ^(UIActivityType activityType, BOOL completed,
                                         NSArray *returnedItems, NSError *activityError) {
        // Some destinations (Photos) finish copying after the sheet reports done.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [NSFileManager.defaultManager removeItemAtURL:file.URLByDeletingLastPathComponent error:nil];
        });
    };
    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (popover != nil) {
        UIView *view = presenter.view;
        popover.sourceView = view;
        popover.sourceRect = CGRectMake(CGRectGetMidX(view.bounds), CGRectGetMidY(view.bounds), 1, 1);
        popover.permittedArrowDirections = 0;
    }
    [presenter presentViewController:sheet animated:YES completion:nil];
}

@end
