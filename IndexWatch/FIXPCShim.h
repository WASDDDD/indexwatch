#import <Foundation/Foundation.h>

/// Discover the mach service names registered for the com.apple.fileindexerd job
/// by reading the launchd plist files the system ships.
NSDictionary *fi_discover_services(void);

/// Connect to a fileindexerd mach service and try to list scan roots.
/// Tries the iOS 27 style protocol first, then the iOS 26 style protocol.
/// Returns keys: ok, service, api ("27"/"26"), roots ([String]), error, events ([String]).
NSDictionary *fi_probe(NSString *service, double timeout);

/// Call one fileindexerd method. action is one of "start", "stop", "queue", "status".
/// api is the value returned by fi_probe ("27" or "26"). rootID may be nil for api 26.
/// Returns keys: ok, value (long long, for "status"), error, events ([String]).
NSDictionary *fi_trigger(NSString *service, NSString *api, NSString *action,
                         NSString *rootID, double timeout);

/// Post a Darwin notification. Returns notify_post's status code.
NSNumber *fi_darwin_post(NSString *name);
