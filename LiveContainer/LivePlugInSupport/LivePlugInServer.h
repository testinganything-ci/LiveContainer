#pragma once

#import <Foundation/Foundation.h>

typedef NS_ENUM(int64_t, LCLivePlugInCommand) {
    LCLivePlugInCommandLaunchConfiguration = 1,
    LCLivePlugInCommandError = 2,
    LCLivePlugInCommandConnect = 3,
};

static const NSTimeInterval LCLivePlugInLaunchTimeout = 30;

// Returned by LivePlugInMain when the host confirms this LiveProcess instance
// was not launched as a guest extension (e.g. RefreshHandler started it for
// built-in SideStore refresh). The caller must fall through to the normal
// NSExtensionMain path instead of waiting for a guest configuration.
static const int LCLivePlugInNotGuestExitCode = -2;
#define LC_NOT_GUEST_PLUGIN_ERROR @"LCNotGuestPlugIn"

static inline NSString *LCLivePlugInServiceName(NSString *appGroup, pid_t hostPID) {
    return [NSString stringWithFormat:@"%@.LiveContainer.LivePlugIn-%d", appGroup, hostPID];
}

@interface LCLivePlugIn : NSObject
@property(nonatomic) pid_t pid;
+ (void)startServer;
+ (void)resolvePendingRequests;
- (instancetype)initWithUUID:(NSUUID*)identifier configuration:(NSDictionary *)configuration;
@end
