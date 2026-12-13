//
//  AppDelegate.m
//  ClaudeLegacy
//
//  Created by user on 3/9/26.
//

#import "AppDelegate.h"
#import "NotificationBridge.h"

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    // Become the notification center's delegate now, so a notification tap that
    // launches the app is delivered.
    [NotificationBridge shared];
    return YES;
}

- (UISceneConfiguration *)application:(UIApplication *)application configurationForConnectingSceneSession:(UISceneSession *)connectingSceneSession options:(UISceneConnectionOptions *)options {
    return [[UISceneConfiguration alloc] initWithName:@"Default Configuration" sessionRole:connectingSceneSession.role];
}

@end
