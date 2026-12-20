#import "FIXPCShim.h"
#import <notify.h>
#import <errno.h>

/*
   fileindexerd (com.apple.fileindexerd) vends an NSXPCListener whose protocol is
   FileIndexerDaemon.FileIndexerProtocol. The method set changed between iOS 26 and
   iOS 27, so both shapes are declared here and tried in turn.

   iOS 27 (24A...): per-root methods
     - (void)getRootIDsWithCompletionHandler:(void (^)(NSArray *, NSError *))handler;
     - (void)startScanFor:(NSString *)rootID completionHandler:(void (^)(NSError *))handler;
     - (void)stopScanFor:(NSString *)rootID completionHandler:(void (^)(NSError *))handler;
     - (void)queueScanFor:(NSString *)rootID completionHandler:(void (^)(NSError *))handler;
     - (void)scanStatusFor:(NSString *)rootID completionHandler:(void (^)(long long, NSError *))handler;

   iOS 26:
     - (void)getRootsWithCompletionHandler:(void (^)(NSArray *, NSArray *, NSError *))handler;
     - (void)startScanWithCompletionHandler:(void (^)(NSError *))handler;
     - (void)stopScanWithCompletionHandler:(void (^)(NSError *))handler;
     - (void)scanStatusWithCompletionHandler:(void (^)(long long, NSError *))handler;
 */

@protocol FIProto27 <NSObject>
- (void)getRootIDsWithCompletionHandler:(void (^)(NSArray *roots, NSError *error))handler;
- (void)startScanFor:(NSString *)rootID completionHandler:(void (^)(NSError *error))handler;
- (void)stopScanFor:(NSString *)rootID completionHandler:(void (^)(NSError *error))handler;
- (void)queueScanFor:(NSString *)rootID completionHandler:(void (^)(NSError *error))handler;
- (void)scanStatusFor:(NSString *)rootID completionHandler:(void (^)(long long status, NSError *error))handler;
@end

@protocol FIProto26 <NSObject>
- (void)getRootsWithCompletionHandler:(void (^)(NSArray *a, NSArray *b, NSError *error))handler;
- (void)startScanWithCompletionHandler:(void (^)(NSError *error))handler;
- (void)stopScanWithCompletionHandler:(void (^)(NSError *error))handler;
- (void)scanStatusWithCompletionHandler:(void (^)(long long status, NSError *error))handler;
@end

static NSString *FIErrText(NSError *e) {
    if (!e) return @"";
    return [NSString stringWithFormat:@"%@ %ld %@", e.domain ?: @"?", (long)e.code, e.localizedDescription ?: @""];
}

static void FILog(NSMutableArray *events, NSLock *lock, NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    [lock lock];
    if (events.count < 40) [events addObject:line];
    [lock unlock];
}

static NSXPCConnection *FIMakeConnection(NSString *service, Protocol *proto,
                                         NSMutableArray *events, NSLock *lock) {
    // initWithMachServiceName:options: is marked unavailable in the iOS SDK even though
    // the class still implements it. Pass options as nil (0), same trick as the hotd0g shim.
    SEL initSel = NSSelectorFromString(@"initWithMachServiceName:options:");
    NSXPCConnection *c = [[NSXPCConnection alloc] performSelector:initSel withObject:service withObject:nil];
    if (!c) return nil;
    [c setRemoteObjectInterface:[NSXPCInterface interfaceWithProtocol:proto]];
    [c setInterruptionHandler:^{
        FILog(events, lock, @"interrupted");
    }];
    [c setInvalidationHandler:^{
        FILog(events, lock, @"invalidated");
    }];
    [c resume];
    return c;
}

static NSArray *FISnapshot(NSMutableArray *events, NSLock *lock) {
    [lock lock];
    NSArray *copy = [events copy];
    [lock unlock];
    return copy;
}

#pragma mark - discovery

static void FICollectJob(id obj, NSMutableArray *services, NSMutableArray *labels) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = (NSDictionary *)obj;
        BOOL match = NO;
        id label = d[@"Label"];
        if ([label isKindOfClass:[NSString class]] && [label isEqualToString:@"com.apple.fileindexerd"]) match = YES;
        id prog = d[@"Program"];
        if ([prog isKindOfClass:[NSString class]] && [(NSString *)prog containsString:@"fileindexerd"]) match = YES;
        id args = d[@"ProgramArguments"];
        if ([args isKindOfClass:[NSArray class]]) {
            for (id a in (NSArray *)args) {
                if ([a isKindOfClass:[NSString class]] && [(NSString *)a containsString:@"fileindexerd"]) { match = YES; break; }
            }
        }
        if (match) {
            if ([label isKindOfClass:[NSString class]]) [labels addObject:label];
            id ms = d[@"MachServices"];
            if ([ms isKindOfClass:[NSDictionary class]]) {
                [services addObjectsFromArray:[(NSDictionary *)ms allKeys]];
            } else if ([ms isKindOfClass:[NSArray class]]) {
                [services addObjectsFromArray:(NSArray *)ms];
            }
        }
        for (id v in [d allValues]) FICollectJob(v, services, labels);
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)obj) FICollectJob(v, services, labels);
    }
}

NSDictionary *fi_discover_services(void) {
    NSArray<NSString *> *paths = @[
        @"/System/Library/LaunchDaemons/com.apple.fileindexerd.plist",
        @"/System/Library/xpc/launchd.plist",
    ];
    NSMutableArray *services = [NSMutableArray array];
    NSMutableArray *labels = [NSMutableArray array];
    NSMutableArray *notes = [NSMutableArray array];
    for (NSString *p in paths) {
        NSError *err = nil;
        NSData *data = [NSData dataWithContentsOfFile:p options:0 error:&err];
        if (!data) {
            [notes addObject:[NSString stringWithFormat:@"%@ 读取失败 %@", p, FIErrText(err)]];
            continue;
        }
        id plist = [NSPropertyListSerialization propertyListWithData:data
                                                             options:NSPropertyListImmutable
                                                              format:NULL
                                                               error:&err];
        if (!plist) {
            [notes addObject:[NSString stringWithFormat:@"%@ 解析失败 %@", p, FIErrText(err)]];
            continue;
        }
        NSUInteger before = services.count;
        FICollectJob(plist, services, labels);
        [notes addObject:[NSString stringWithFormat:@"%@ 已读 %lu 字节，匹配到 %lu 个 MachService",
                          p, (unsigned long)data.length, (unsigned long)(services.count - before)]];
    }
    NSArray *uniq = [[[NSOrderedSet alloc] initWithArray:services] array];
    NSArray *uniqLabels = [[[NSOrderedSet alloc] initWithArray:labels] array];
    return @{ @"services": uniq ?: @[], @"labels": uniqLabels ?: @[], @"notes": notes };
}

#pragma mark - probe

static NSDictionary *FIProbe27(NSString *service, double timeout,
                               NSMutableArray *events, NSLock *lock) {
    NSXPCConnection *c = FIMakeConnection(service, @protocol(FIProto27), events, lock);
    if (!c) return @{ @"ok": @NO, @"error": @"could not create connection" };
    __block NSArray *roots = nil;
    __block NSError *rerr = nil;
    __block BOOL replied = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    id<FIProto27> proxy = [c remoteObjectProxyWithErrorHandler:^(NSError *e) {
        FILog(events, lock, @"[27] proxy error %@", FIErrText(e));
        dispatch_semaphore_signal(sem);
    }];
    [proxy getRootIDsWithCompletionHandler:^(NSArray *r, NSError *e) {
        roots = r;
        rerr = e;
        replied = YES;
        dispatch_semaphore_signal(sem);
    }];
    long w = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    if (w != 0) {
        [c invalidate];
        return @{ @"ok": @NO, @"error": @"timeout waiting for getRootIDsWithCompletionHandler" };
    }
    [c invalidate];
    if (!replied) {
        return @{ @"ok": @NO, @"error": @"no reply (proxy error)" };
    }
    if (rerr) {
        return @{ @"ok": @NO, @"error": [NSString stringWithFormat:@"daemon error %@", FIErrText(rerr)] };
    }
    NSMutableArray *strs = [NSMutableArray array];
    for (id r in roots ?: @[]) {
        NSString *s = [r isKindOfClass:[NSString class]] ? (NSString *)r : [r description];
        if (s) [strs addObject:s];
    }
    return @{ @"ok": @YES, @"api": @"27", @"roots": strs, @"error": @"" };
}

static NSDictionary *FIProbe26(NSString *service, double timeout,
                               NSMutableArray *events, NSLock *lock) {
    NSXPCConnection *c = FIMakeConnection(service, @protocol(FIProto26), events, lock);
    if (!c) return @{ @"ok": @NO, @"error": @"could not create connection" };
    __block NSArray *a = nil;
    __block NSArray *b = nil;
    __block NSError *rerr = nil;
    __block BOOL replied = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    id<FIProto26> proxy = [c remoteObjectProxyWithErrorHandler:^(NSError *e) {
        FILog(events, lock, @"[26] proxy error %@", FIErrText(e));
        dispatch_semaphore_signal(sem);
    }];
    [proxy getRootsWithCompletionHandler:^(NSArray *ra, NSArray *rb, NSError *e) {
        a = ra;
        b = rb;
        rerr = e;
        replied = YES;
        dispatch_semaphore_signal(sem);
    }];
    long w = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    if (w != 0) {
        [c invalidate];
        return @{ @"ok": @NO, @"error": @"timeout waiting for getRootsWithCompletionHandler" };
    }
    [c invalidate];
    if (!replied) return @{ @"ok": @NO, @"error": @"no reply (proxy error)" };
    if (rerr) return @{ @"ok": @NO, @"error": [NSString stringWithFormat:@"daemon error %@", FIErrText(rerr)] };
    NSMutableArray *strs = [NSMutableArray array];
    for (NSArray *src in @[a ?: @[], b ?: @[]]) {
        for (id r in src) {
            NSString *s = [r isKindOfClass:[NSString class]] ? (NSString *)r : [r description];
            if (s) [strs addObject:s];
        }
    }
    return @{ @"ok": @YES, @"api": @"26", @"roots": strs, @"error": @"" };
}

NSDictionary *fi_probe(NSString *service, double timeout) {
    NSMutableArray *events = [NSMutableArray array];
    NSLock *lock = [NSLock new];
    if (!service.length) return @{ @"ok": @NO, @"error": @"empty service name", @"events": @[] };
    if (timeout <= 0) timeout = 3.0;

    NSDictionary *r27 = FIProbe27(service, timeout, events, lock);
    if ([r27[@"ok"] boolValue]) {
        NSMutableDictionary *out = [r27 mutableCopy];
        out[@"service"] = service;
        out[@"events"] = FISnapshot(events, lock);
        return out;
    }
    FILog(events, lock, @"[27] %@", r27[@"error"] ?: @"failed");

    NSDictionary *r26 = FIProbe26(service, timeout, events, lock);
    if ([r26[@"ok"] boolValue]) {
        NSMutableDictionary *out = [r26 mutableCopy];
        out[@"service"] = service;
        out[@"events"] = FISnapshot(events, lock);
        return out;
    }
    FILog(events, lock, @"[26] %@", r26[@"error"] ?: @"failed");

    return @{ @"ok": @NO, @"service": service, @"api": @"",
              @"roots": @[],
              @"error": [NSString stringWithFormat:@"27: %@ | 26: %@", r27[@"error"] ?: @"?", r26[@"error"] ?: @"?"],
              @"events": FISnapshot(events, lock) };
}

#pragma mark - trigger

NSDictionary *fi_trigger(NSString *service, NSString *api, NSString *action,
                         NSString *rootID, double timeout) {
    NSMutableArray *events = [NSMutableArray array];
    NSLock *lock = [NSLock new];
    if (!service.length) return @{ @"ok": @NO, @"error": @"empty service name", @"events": @[] };
    if (timeout <= 0) timeout = 4.0;
    BOOL is27 = [api isEqualToString:@"27"];

    NSXPCConnection *c = FIMakeConnection(service, is27 ? @protocol(FIProto27) : @protocol(FIProto26), events, lock);
    if (!c) return @{ @"ok": @NO, @"error": @"could not create connection", @"events": @[] };

    __block BOOL replied = NO;
    __block NSError *rerr = nil;
    __block long long value = 0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);

    void (^errBlock)(NSError *) = ^(NSError *e) {
        FILog(events, lock, @"proxy error %@", FIErrText(e));
        dispatch_semaphore_signal(sem);
    };
    void (^doneBlock)(NSError *) = ^(NSError *e) {
        rerr = e;
        replied = YES;
        dispatch_semaphore_signal(sem);
    };

    BOOL sent = NO;
    if (is27) {
        id<FIProto27> proxy = [c remoteObjectProxyWithErrorHandler:errBlock];
        if ([action isEqualToString:@"start"]) {
            [proxy startScanFor:rootID ?: @"" completionHandler:doneBlock];
            sent = YES;
        } else if ([action isEqualToString:@"stop"]) {
            [proxy stopScanFor:rootID ?: @"" completionHandler:doneBlock];
            sent = YES;
        } else if ([action isEqualToString:@"queue"]) {
            [proxy queueScanFor:rootID ?: @"" completionHandler:doneBlock];
            sent = YES;
        } else if ([action isEqualToString:@"status"]) {
            [proxy scanStatusFor:rootID ?: @"" completionHandler:^(long long status, NSError *e) {
                value = status;
                doneBlock(e);
            }];
            sent = YES;
        }
    } else {
        id<FIProto26> proxy = [c remoteObjectProxyWithErrorHandler:errBlock];
        if ([action isEqualToString:@"start"]) {
            [proxy startScanWithCompletionHandler:doneBlock];
            sent = YES;
        } else if ([action isEqualToString:@"stop"]) {
            [proxy stopScanWithCompletionHandler:doneBlock];
            sent = YES;
        } else if ([action isEqualToString:@"status"]) {
            [proxy scanStatusWithCompletionHandler:^(long long status, NSError *e) {
                value = status;
                doneBlock(e);
            }];
            sent = YES;
        } else if ([action isEqualToString:@"queue"]) {
            // API 26 only has queueScanFor:(NSURL *) - skip the URL form.
            [c invalidate];
            return @{ @"ok": @NO, @"error": @"queue is not available on the iOS 26 protocol", @"events": @[] };
        }
    }
    if (!sent) {
        [c invalidate];
        return @{ @"ok": @NO, @"error": [NSString stringWithFormat:@"unknown action %@", action], @"events": @[] };
    }

    long w = dispatch_semaphore_wait(sem,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
    [c invalidate];
    if (w != 0) {
        return @{ @"ok": @NO, @"error": [NSString stringWithFormat:@"timeout waiting for %@ reply", action],
                  @"value": @(0), @"events": FISnapshot(events, lock) };
    }
    if (!replied) {
        return @{ @"ok": @NO, @"error": @"no reply (proxy error)", @"value": @(0),
                  @"events": FISnapshot(events, lock) };
    }
    if (rerr) {
        return @{ @"ok": @NO, @"error": [NSString stringWithFormat:@"daemon error %@", FIErrText(rerr)],
                  @"value": @(value), @"events": FISnapshot(events, lock) };
    }
    return @{ @"ok": @YES, @"error": @"", @"value": @(value), @"events": FISnapshot(events, lock) };
}

#pragma mark - darwin notify

NSNumber *fi_darwin_post(NSString *name) {
    if (!name.length) return @(EINVAL);
    return @(notify_post(name.UTF8String));
}
