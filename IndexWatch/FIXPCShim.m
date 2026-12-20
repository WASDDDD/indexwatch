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

static NSXPCConnection *IWConnWithOptions(NSString *service, NSUInteger options) {
    SEL sel = NSSelectorFromString(@"initWithMachServiceName:options:");
    NSMethodSignature *sig = [[NSXPCConnection class] instanceMethodSignatureForSelector:sel];
    if (!sig) return nil;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    id target = [NSXPCConnection alloc];
    inv.target = target;
    inv.selector = sel;
    NSString *svc = service;
    NSUInteger opt = options;
    [inv setArgument:&svc atIndex:2];
    [inv setArgument:&opt atIndex:3];
    @try {
        [inv invoke];
    } @catch (NSException *e) {
        return nil;
    }
    void *ret = NULL;
    [inv getReturnValue:&ret];
    if (!ret) return nil;
    if ((__bridge void *)target == ret) return target;
    return (__bridge NSXPCConnection *)ret;
}

static NSXPCConnection *FIMakeConnection(NSString *service, Protocol *proto,
                                         NSMutableArray *events, NSLock *lock,
                                         NSUInteger options) {
    NSXPCConnection *c = nil;
    if (options == 0) {
        // initWithMachServiceName:options: is marked unavailable in the iOS SDK even though
        // the class still implements it. Pass options as nil (0), same trick as the hotd0g shim.
        SEL initSel = NSSelectorFromString(@"initWithMachServiceName:options:");
        c = [[NSXPCConnection alloc] performSelector:initSel withObject:service withObject:nil];
    } else {
        c = IWConnWithOptions(service, options);
    }
    if (!c) return nil;
    [c setRemoteObjectInterface:[NSXPCInterface interfaceWithProtocol:proto]];
    [c setInterruptionHandler:^{
        FILog(events, lock, @"interrupted (opt%lu)", (unsigned long)options);
    }];
    [c setInvalidationHandler:^{
        FILog(events, lock, @"invalidated (opt%lu)", (unsigned long)options);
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

static NSString *FIDescribeValue(id v, int depth) {
    if (depth > 4) return @"…";
    if ([v isKindOfClass:[NSString class]]) return (NSString *)v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    if ([v isKindOfClass:[NSDate class]]) return [(NSDate *)v description];
    if ([v isKindOfClass:[NSArray class]]) {
        NSMutableArray *parts = [NSMutableArray array];
        for (id x in (NSArray *)v) [parts addObject:FIDescribeValue(x, depth + 1)];
        return [parts componentsJoinedByString:@", "];
    }
    if ([v isKindOfClass:[NSDictionary class]]) {
        NSMutableArray *parts = [NSMutableArray array];
        NSArray *keys = [[(NSDictionary *)v allKeys] sortedArrayUsingSelector:@selector(compare:)];
        for (id k in keys) {
            [parts addObject:[NSString stringWithFormat:@"%@=%@", k, FIDescribeValue([(NSDictionary *)v objectForKey:k], depth + 1)]];
        }
        return [parts componentsJoinedByString:@"; "];
    }
    return [v description] ?: @"?";
}

static void FICollectNames(id v, NSMutableArray *out, int depth) {
    if (depth > 6) return;
    if ([v isKindOfClass:[NSDictionary class]]) {
        for (id k in (NSDictionary *)v) {
            if ([k isKindOfClass:[NSString class]] && [(NSString *)k rangeOfString:@"."].location != NSNotFound) {
                [out addObject:k];
            }
            FICollectNames([(NSDictionary *)v objectForKey:k], out, depth + 1);
        }
    } else if ([v isKindOfClass:[NSArray class]]) {
        for (id x in (NSArray *)v) FICollectNames(x, out, depth + 1);
    } else if ([v isKindOfClass:[NSString class]] && [(NSString *)v rangeOfString:@"com.apple"].location != NSNotFound) {
        [out addObject:v];
    }
}

static void FICollectJob(id obj, NSMutableArray *services, NSMutableArray *labels,
                         NSMutableArray *jobLines, NSMutableArray *launchNames, int depth) {
    if (depth > 8) return;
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
            NSArray *keys = [[d allKeys] sortedArrayUsingSelector:@selector(compare:)];
            for (id k in keys) {
                if ([k isEqual:@"MachServices"]) continue;
                if ([k isEqual:@"ProgramArguments"] || [k isEqual:@"Program"] || [k isEqual:@"Label"]) {
                    // keep these: they are the most useful lines
                }
                NSString *line = [NSString stringWithFormat:@"%@: %@", k, FIDescribeValue(d[k], 0)];
                if (line.length > 420) line = [[line substringToIndex:420] stringByAppendingString:@"…"];
                if ([jobLines count] < 40) [jobLines addObject:line];
            }
            if ([ms isKindOfClass:[NSDictionary class]]) {
                NSMutableArray *names = [NSMutableArray array];
                for (id mk in [(NSDictionary *)ms allKeys]) {
                    [names addObject:[NSString stringWithFormat:@"%@(%@)", mk, FIDescribeValue([(NSDictionary *)ms objectForKey:mk], 0)]];
                }
                if ([jobLines count] < 40) {
                    [jobLines addObject:[NSString stringWithFormat:@"MachServices: %@", [names componentsJoinedByString:@", "]]];
                }
            }
            if (d[@"LaunchEvents"]) FICollectNames(d[@"LaunchEvents"], launchNames, 0);
        }
        for (id v in [d allValues]) FICollectJob(v, services, labels, jobLines, launchNames, depth + 1);
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)obj) FICollectJob(v, services, labels, jobLines, launchNames, depth + 1);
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
    NSMutableArray *jobLines = [NSMutableArray array];
    NSMutableArray *launchNames = [NSMutableArray array];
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
        FICollectJob(plist, services, labels, jobLines, launchNames, 0);
        [notes addObject:[NSString stringWithFormat:@"%@ 已读 %lu 字节，匹配到 %lu 个 MachService",
                          p, (unsigned long)data.length, (unsigned long)(services.count - before)]];
    }
    NSArray *uniq = [[[NSOrderedSet alloc] initWithArray:services] array];
    NSArray *uniqLabels = [[[NSOrderedSet alloc] initWithArray:labels] array];
    NSArray *uniqJob = [[[NSOrderedSet alloc] initWithArray:jobLines] array];
    NSArray *uniqLaunch = [[[NSOrderedSet alloc] initWithArray:launchNames] array];
    return @{ @"services": uniq ?: @[], @"labels": uniqLabels ?: @[],
              @"notes": notes, @"job": uniqJob ?: @[], @"launch_events": uniqLaunch ?: @[] };
}

#pragma mark - probe

static NSDictionary *FIProbeOk(NSString *service, NSString *api, NSArray *roots) {
    NSMutableArray *strs = [NSMutableArray array];
    for (id r in roots ?: @[]) {
        NSString *s = [r isKindOfClass:[NSString class]] ? (NSString *)r : [r description];
        if (s) [strs addObject:s];
    }
    return @{ @"ok": @YES, @"api": api, @"roots": strs, @"error": @"", @"dead": @NO };
}

static NSDictionary *FIProbe27(NSString *service, double timeout, NSUInteger options,
                               NSMutableArray *events, NSLock *lock) {
    NSXPCConnection *c = FIMakeConnection(service, @protocol(FIProto27), events, lock, options);
    if (!c) return @{ @"ok": @NO, @"dead": @YES, @"error": @"could not create connection" };
    __block NSArray *roots = nil;
    __block NSError *rerr = nil;
    __block NSError *perr = nil;
    __block BOOL replied = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    id<FIProto27> proxy = [c remoteObjectProxyWithErrorHandler:^(NSError *e) {
        perr = e;
        FILog(events, lock, @"[27/opt%lu] proxy error %@", (unsigned long)options, FIErrText(e));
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
        return @{ @"ok": @NO, @"dead": @NO, @"error": @"timeout waiting for getRootIDsWithCompletionHandler" };
    }
    [c invalidate];
    if (!replied) {
        if (perr) return @{ @"ok": @NO, @"dead": @YES,
                            @"error": [NSString stringWithFormat:@"proxy error %@", FIErrText(perr)] };
        return @{ @"ok": @NO, @"dead": @NO, @"error": @"no reply" };
    }
    if (rerr) {
        return @{ @"ok": @NO, @"dead": @NO, @"error": [NSString stringWithFormat:@"daemon error %@", FIErrText(rerr)] };
    }
    return FIProbeOk(service, @"27", roots);
}

static NSDictionary *FIProbe26(NSString *service, double timeout, NSUInteger options,
                               NSMutableArray *events, NSLock *lock) {
    NSXPCConnection *c = FIMakeConnection(service, @protocol(FIProto26), events, lock, options);
    if (!c) return @{ @"ok": @NO, @"dead": @YES, @"error": @"could not create connection" };
    __block NSArray *a = nil;
    __block NSArray *b = nil;
    __block NSError *rerr = nil;
    __block NSError *perr = nil;
    __block BOOL replied = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    id<FIProto26> proxy = [c remoteObjectProxyWithErrorHandler:^(NSError *e) {
        perr = e;
        FILog(events, lock, @"[26/opt%lu] proxy error %@", (unsigned long)options, FIErrText(e));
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
        return @{ @"ok": @NO, @"dead": @NO, @"error": @"timeout waiting for getRootsWithCompletionHandler" };
    }
    [c invalidate];
    if (!replied) {
        if (perr) return @{ @"ok": @NO, @"dead": @YES,
                            @"error": [NSString stringWithFormat:@"proxy error %@", FIErrText(perr)] };
        return @{ @"ok": @NO, @"dead": @NO, @"error": @"no reply" };
    }
    if (rerr) return @{ @"ok": @NO, @"dead": @NO, @"error": [NSString stringWithFormat:@"daemon error %@", FIErrText(rerr)] };
    NSArray *roots = [(a ?: @[]) arrayByAddingObjectsFromArray:(b ?: @[])];
    return FIProbeOk(service, @"26", roots);
}

NSDictionary *fi_probe(NSString *service, double timeout) {
    NSMutableArray *events = [NSMutableArray array];
    NSLock *lock = [NSLock new];
    if (!service.length) return @{ @"ok": @NO, @"error": @"empty service name", @"events": @[] };
    if (timeout <= 0) timeout = 3.0;

    NSDictionary *last27 = nil;
    NSDictionary *last26 = nil;
    for (NSUInteger opts = 0; opts <= 1; opts++) {
        NSDictionary *r27 = FIProbe27(service, timeout, opts, events, lock);
        last27 = r27;
        if ([r27[@"ok"] boolValue]) {
            NSMutableDictionary *out = [r27 mutableCopy];
            out[@"service"] = service;
            out[@"events"] = FISnapshot(events, lock);
            return out;
        }
        BOOL dead27 = [r27[@"dead"] boolValue];
        FILog(events, lock, @"[27/opt%lu] %@", (unsigned long)opts, r27[@"error"] ?: @"failed");
        if (!dead27) {
            NSDictionary *r26 = FIProbe26(service, timeout, opts, events, lock);
            last26 = r26;
            if ([r26[@"ok"] boolValue]) {
                NSMutableDictionary *out = [r26 mutableCopy];
                out[@"service"] = service;
                out[@"events"] = FISnapshot(events, lock);
                return out;
            }
            FILog(events, lock, @"[26/opt%lu] %@", (unsigned long)opts, r26[@"error"] ?: @"failed");
        }
    }
    NSString *e27 = last27[@"error"] ?: @"?";
    NSString *e26 = last26[@"error"] ?: @"(skipped)";
    return @{ @"ok": @NO, @"service": service, @"api": @"", @"roots": @[],
              @"dead": @([last27[@"dead"] boolValue] || [last26[@"dead"] boolValue]),
              @"error": [NSString stringWithFormat:@"27: %@ | 26: %@", e27, e26],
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

    NSXPCConnection *c = FIMakeConnection(service, is27 ? @protocol(FIProto27) : @protocol(FIProto26), events, lock, 0);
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
