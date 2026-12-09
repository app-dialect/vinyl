// Bridges the system-wide "Now Playing" session (MediaRemote) to Vinyl.
//
// Since macOS 15.4 MediaRemote only answers Apple-signed clients, so this library is
// loaded into /usr/bin/perl (an Apple platform binary) and streams JSON lines to stdout.
// Entry points are installed as perl XSUBs; their arguments are ignored.

#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>

typedef void (*MRGetNowPlayingInfo)(dispatch_queue_t, void (^)(NSDictionary *));
typedef void (*MRGetIsPlaying)(dispatch_queue_t, void (^)(Boolean));
typedef void (*MRGetPID)(dispatch_queue_t, void (^)(int));
typedef void (*MRRegister)(dispatch_queue_t);
typedef Boolean (*MRSendCommand)(int, NSDictionary *);
typedef void (*MRReadClients)(dispatch_queue_t, void (^)(NSArray *));
typedef int (*MRClientPID)(id);
typedef CFStringRef (*MRClientString)(id);
typedef void (*MRReadPlayer)(id, BOOL, dispatch_queue_t, void (^)(NSDictionary *, CFTypeRef));
typedef void (*MRReadState)(id, dispatch_queue_t, void (^)(unsigned));
typedef CFDataRef (*MRCopyArtwork)(CFTypeRef);
typedef void (^SessionReply)(NSDictionary *, int, BOOL, NSString *);
typedef Boolean (*MRSendToPlayer)(int, NSDictionary *, id, unsigned, dispatch_queue_t, void (^)(unsigned, NSArray *));

static void *mediaRemote;
static MRGetNowPlayingInfo getInfo;
static MRGetIsPlaying getIsPlaying;
static MRGetPID getPID;
static NSData *lastArtwork;
static NSArray *lastItem;
static NSNumber *lastElapsed;
static NSDate *lastTimestamp;
static double lastPosition;
static double lastRate;
static NSDate *lastRead;
static BOOL emitScheduled;
static BOOL reading;
static BOOL needsRead;
static BOOL wasPlaying;
static NSUInteger readSequence;
static int lastActivePID;
static NSString *lastRegisteredBundle;

static BOOL loadMediaRemote(void) {
    if (mediaRemote) return YES;
    mediaRemote = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW);
    if (!mediaRemote) return NO;
    getInfo = (MRGetNowPlayingInfo)dlsym(mediaRemote, "MRMediaRemoteGetNowPlayingInfo");
    getIsPlaying = (MRGetIsPlaying)dlsym(mediaRemote, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
    getPID = (MRGetPID)dlsym(mediaRemote, "MRMediaRemoteGetNowPlayingApplicationPID");
    return getInfo && getIsPlaying && getPID;
}

static void writeLine(NSDictionary *payload) {
    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!json) return;
    fwrite(json.bytes, 1, json.length, stdout);
    fputc('\n', stdout);
    fflush(stdout);
}

static id number(NSDictionary *info, NSString *key) {
    id value = info[key];
    return [value isKindOfClass:[NSNumber class]] ? value : nil;
}

static NSString *string(NSDictionary *info, NSString *key) {
    id value = info[key];
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

static NSString *itemIdentifier(NSDictionary *info) {
    id value = info[@"kMRMediaRemoteNowPlayingInfoContentItemIdentifier"]
        ?: info[@"kMRMediaRemoteNowPlayingInfoUniqueIdentifier"];
    return [value description] ?: @"";
}

static id playerPath(int pid, NSString *bundleID) {
    Class pathClass = NSClassFromString(@"MRPlayerPath");
    Class clientClass = NSClassFromString(@"MRClient");
    SEL localPath = NSSelectorFromString(@"localPlayerPath");
    SEL initClient = NSSelectorFromString(@"initWithBundleIdentifier:");
    if (!bundleID.length || ![pathClass respondsToSelector:localPath]
        || ![clientClass instancesRespondToSelector:initClient]) return nil;

    id path = [((id (*)(id, SEL))objc_msgSend)(pathClass, localPath) copy];
    // Invoke the private initializer through an init-family selector for ARC.
    typedef id __attribute__((ns_returns_retained)) (*ClientInitializer)(id __attribute__((ns_consumed)), SEL, NSString *);
    id client = ((ClientInitializer)objc_msgSend)([clientClass alloc], initClient, bundleID);
    SEL setPID = NSSelectorFromString(@"setProcessIdentifier:");
    SEL setClient = NSSelectorFromString(@"setClient:");
    SEL setPlayer = NSSelectorFromString(@"setPlayer:");
    if (![client respondsToSelector:setPID] || ![path respondsToSelector:setClient] || ![path respondsToSelector:setPlayer]) return nil;
    ((void (*)(id, SEL, int))objc_msgSend)(client, setPID, pid);
    ((void (*)(id, SEL, id))objc_msgSend)(path, setClient, client);
    ((void (*)(id, SEL, id))objc_msgSend)(path, setPlayer, nil);
    return path;
}

static void preferPlayingClient(NSDictionary *fallback, int fallbackPID, SessionReply reply) {
    MRReadClients readClients = (MRReadClients)dlsym(mediaRemote, "MRMediaRemoteGetNowPlayingClients");
    MRClientPID clientPID = (MRClientPID)dlsym(mediaRemote, "MRNowPlayingClientGetProcessIdentifier");
    MRClientString parentID = (MRClientString)dlsym(mediaRemote, "MRNowPlayingClientGetParentAppBundleIdentifier");
    MRReadPlayer readPlayer = (MRReadPlayer)dlsym(mediaRemote, "MRMediaRemoteGetNowPlayingInfoForPlayer");
    MRReadState readState = (MRReadState)dlsym(mediaRemote, "MRMediaRemoteGetPlaybackStateForPlayer");
    MRCopyArtwork copyArtwork = (MRCopyArtwork)dlsym(mediaRemote, "MRNowPlayingArtworkCopyImageData");
    if (!readClients || !clientPID || !readPlayer || !readState) {
        reply(fallback, fallbackPID, NO, nil);
        return;
    }

    dispatch_queue_t queue = dispatch_get_main_queue();
    __block BOOL finished = NO;
    __block NSDictionary *pausedInfo;
    __block NSString *pausedBundle;
    int retainedPID = lastActivePID;
    SessionReply finish = ^(NSDictionary *info, int pid, BOOL playing, NSString *bundleID) {
        if (finished) return;
        finished = YES;
        reply(info, pid, playing, bundleID);
    };
    dispatch_block_t finishPaused = ^{
        if (pausedInfo) finish(pausedInfo, retainedPID, NO, pausedBundle);
        else finish(fallback, fallbackPID, NO, nil);
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), queue, ^{
        finishPaused();
    });
    readClients(queue, ^(NSArray *clients) {
        if (finished) return;
        dispatch_group_t reads = dispatch_group_create();
        NSMutableSet<NSNumber *> *seen = [NSMutableSet set];
        for (id client in clients) {
            if (seen.count >= 12) break;
            int pid = clientPID(client);
            if (pid <= 0 || [seen containsObject:@(pid)]) continue;
            [seen addObject:@(pid)];
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            NSString *registeredBundle = parentID ? (__bridge NSString *)parentID(client) : nil;
            id path = app.isTerminated ? nil : playerPath(pid, app.bundleIdentifier ?: registeredBundle);
            if (!path) continue;
            dispatch_group_enter(reads);
            readState(path, queue, ^(unsigned state) {
                if (finished || state == 3 || state == 4 || (state == 2 && pid != retainedPID)) {
                    dispatch_group_leave(reads);
                    return;
                }
                readPlayer(path, YES, queue, ^(NSDictionary *info, CFTypeRef artwork) {
                    double rate = [number(info, @"kMRMediaRemoteNowPlayingInfoPlaybackRate") doubleValue];
                    BOOL playing = state == 1 || (state != 2 && rate > 0);
                    if (!finished && (playing || pid == retainedPID)
                        && (string(info, @"kMRMediaRemoteNowPlayingInfoTitle").length
                            || string(info, @"kMRMediaRemoteNowPlayingInfoArtist").length)) {
                        NSMutableDictionary *result = [info mutableCopy];
                        if (artwork && copyArtwork) {
                            NSData *data = CFBridgingRelease(copyArtwork(artwork));
                            if (data) result[@"kMRMediaRemoteNowPlayingInfoArtworkData"] = data;
                        }
                        if (playing) {
                            finish(result, pid, YES, registeredBundle);
                        } else {
                            pausedInfo = result;
                            pausedBundle = registeredBundle;
                        }
                    }
                    dispatch_group_leave(reads);
                });
            });
        }
        dispatch_group_notify(reads, queue, finishPaused);
    });
}

static void scheduleEmit(void);

static void publishSession(NSDictionary *info, int pid, BOOL playing, NSString *registeredBundle) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSString *title = string(info, @"kMRMediaRemoteNowPlayingInfoTitle");
    NSString *artist = string(info, @"kMRMediaRemoteNowPlayingInfoArtist");
    NSString *album = string(info, @"kMRMediaRemoteNowPlayingInfoAlbum");
    NSString *identifier = itemIdentifier(info);
    BOOL active = title.length > 0 || artist.length > 0;
    if (pid != lastActivePID || !active) lastRegisteredBundle = nil;
    if (active && registeredBundle.length) lastRegisteredBundle = registeredBundle;
    lastActivePID = active ? pid : 0;
    NSArray *item = !active ? nil
        : identifier.length ? @[@(pid), identifier] : @[@(pid), title, artist, album];
    BOOL sameItem = item && [lastItem isEqualToArray:item];
    if (!sameItem) lastArtwork = nil;
    lastItem = item;
    wasPlaying = active && playing;
    out[@"active"] = @(active);
    out[@"playing"] = @(playing);
    out[@"pid"] = @(pid);
    NSRunningApplication *app = pid > 0 ? [NSRunningApplication runningApplicationWithProcessIdentifier:pid] : nil;
    NSString *bundleID = lastRegisteredBundle ?: app.bundleIdentifier;
    if (bundleID) out[@"bundleID"] = bundleID;
    if (app.bundleIdentifier) out[@"processBundleID"] = app.bundleIdentifier;
    NSRunningApplication *owningApp = lastRegisteredBundle.length
        ? [NSRunningApplication runningApplicationsWithBundleIdentifier:lastRegisteredBundle].firstObject : nil;
    NSString *appName = owningApp.localizedName ?: app.localizedName;
    if (appName) out[@"appName"] = appName;
    if (active) {
        out[@"title"] = title;
        out[@"artist"] = artist;
        out[@"album"] = album;
        NSNumber *duration = number(info, @"kMRMediaRemoteNowPlayingInfoDuration");
        if (duration && isfinite(duration.doubleValue)) out[@"duration"] = duration;
        NSNumber *reportedRate = number(info, @"kMRMediaRemoteNowPlayingInfoPlaybackRate");
        double rate = reportedRate ? reportedRate.doubleValue : 1;
        rate = playing && isfinite(rate) && rate > 0 ? rate : 0;
        out[@"rate"] = @(rate);
        NSNumber *elapsed = number(info, @"kMRMediaRemoteNowPlayingInfoElapsedTime");
        if (elapsed && isfinite(elapsed.doubleValue)) {
            NSDate *now = [NSDate date];
            id rawStamp = info[@"kMRMediaRemoteNowPlayingInfoTimestamp"];
            NSDate *stamp = [rawStamp isKindOfClass:[NSDate class]] ? rawStamp : nil;
            double position = [elapsed doubleValue];
            // Reuse the clock anchor when a player sends the old position during a state change.
            BOOL sameSample = sameItem && [elapsed isEqualToNumber:lastElapsed]
                && (stamp == lastTimestamp || [stamp isEqualToDate:lastTimestamp]);
            if (sameSample && lastRead) {
                position = lastPosition + MAX(0, [now timeIntervalSinceDate:lastRead]) * lastRate;
            } else if (stamp) {
                position += MAX(0, [now timeIntervalSinceDate:stamp]) * rate;
            }
            out[@"elapsed"] = @(position);
            lastElapsed = elapsed;
            lastTimestamp = stamp;
            lastPosition = position;
            lastRate = rate;
            lastRead = now;
        } else if (!sameItem) {
            lastRead = nil;
        }
        if (identifier.length) out[@"id"] = identifier;

        // Artwork is large: only send it when it changes.
        NSData *art = info[@"kMRMediaRemoteNowPlayingInfoArtworkData"];
        if ([art isKindOfClass:[NSData class]] && art.length > 0) {
            if (![art isEqualToData:lastArtwork]) {
                lastArtwork = art;
                out[@"artwork"] = [art base64EncodedStringWithOptions:0];
            }
        }
    }
    writeLine(out);
    reading = NO;
    if (needsRead) {
        needsRead = NO;
        scheduleEmit();
    }
}

static void emit(void) {
    emitScheduled = NO;
    if (reading) {
        needsRead = YES;
        return;
    }
    reading = YES;
    NSUInteger sequence = ++readSequence;
    dispatch_queue_t queue = dispatch_get_main_queue();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), queue, ^{
        // Let Vinyl restart the helper if the system stops answering.
        if (reading && readSequence == sequence) exit(1);
    });
    getInfo(queue, ^(NSDictionary *info) {
        getPID(queue, ^(int pid) {
            getIsPlaying(queue, ^(Boolean playing) {
                if (playing && (string(info, @"kMRMediaRemoteNowPlayingInfoTitle").length
                                || string(info, @"kMRMediaRemoteNowPlayingInfoArtist").length)) {
                    publishSession(info, pid, YES, nil);
                } else {
                    preferPlayingClient(info, pid, ^(NSDictionary *selected, int selectedPID, BOOL selectedPlaying, NSString *bundleID) {
                        publishSession(selected, selectedPID, selectedPlaying, bundleID);
                    });
                }
            });
        });
    });
}

static void scheduleEmit(void) {
    if (emitScheduled) return;
    emitScheduled = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ emit(); });
}

/// Streams one JSON object per change (plus a heartbeat) until the process is killed.
void vinyl_stream(void) {
    @autoreleasepool {
        if (!loadMediaRemote()) {
            writeLine(@{ @"error": @"MediaRemote unavailable" });
            exit(2);
        }
        MRRegister registerFn = (MRRegister)dlsym(mediaRemote, "MRMediaRemoteRegisterForNowPlayingNotifications");
        if (registerFn) registerFn(dispatch_get_main_queue());

        NSArray *names = @[
            @"kMRMediaRemoteNowPlayingInfoDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationDidChangeNotification",
            @"kMRMediaRemoteNowPlayingApplicationClientStateDidChange",
            @"kMRMediaRemotePlayerNowPlayingInfoDidChangeNotification",
            @"kMRMediaRemotePlayerIsPlayingDidChangeNotification",
        ];
        for (NSString *name in names) {
            [[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil usingBlock:^(NSNotification *note) {
                dispatch_async(dispatch_get_main_queue(), ^{ scheduleEmit(); });
            }];
        }
        // Exit when Vinyl goes away (stdin closes).
        dispatch_source_t input = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(input, ^{
            char buffer[256];
            if (read(STDIN_FILENO, buffer, sizeof buffer) <= 0) exit(0);
        });
        dispatch_resume(input);

        __block int ticks = 0;
        [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
            if (++ticks >= (wasPlaying ? 1 : 3)) {
                ticks = 0;
                scheduleEmit();
            }
        }];
        emit();
        CFRunLoopRun();
    }
}

/// Sends a MediaRemote command to the system Now Playing player.
void vinyl_send(void) {
    if (!loadMediaRemote()) exit(2);
    MRSendCommand send = (MRSendCommand)dlsym(mediaRemote, "MRMediaRemoteSendCommand");
    const char *command = getenv("VINYL_COMMAND");
    if (!send || !command) exit(2);
    int action = atoi(command);
    if (action != 2 && action != 4 && action != 5 && action != 24) exit(2);

    const char *rawPosition = getenv("VINYL_POSITION");
    const char *rawPID = getenv("VINYL_PID");
    const char *rawItem = getenv("VINYL_ITEM");
    const char *rawTitle = getenv("VINYL_TITLE");
    const char *rawBundle = getenv("VINYL_PROCESS_BUNDLE");
    NSString *__unsafe_unretained *option =
        (NSString *__unsafe_unretained *)dlsym(mediaRemote, "kMRMediaRemoteOptionPlaybackPosition");
    if (!rawPID || !rawTitle) exit(2);
    double position = 0;
    if (action == 24) {
        if (!rawPosition || !option || !*option) exit(2);
        char *end;
        position = strtod(rawPosition, &end);
        if (end == rawPosition || *end || !isfinite(position) || position < 0) exit(2);
    }
    int pid = atoi(rawPID);
    if (pid <= 0) exit(2);

    dispatch_queue_t queue = dispatch_get_main_queue();
    void (^deliver)(NSDictionary *, id) = ^(NSDictionary *info, id path) {
        if (!info || ![string(info, @"kMRMediaRemoteNowPlayingInfoTitle") isEqualToString:[NSString stringWithUTF8String:rawTitle]]
            || (rawItem && ![itemIdentifier(info) isEqualToString:[NSString stringWithUTF8String:rawItem]])) exit(1);
        NSMutableDictionary *options = [NSMutableDictionary dictionary];
        if (action == 24) {
            double duration = [number(info, @"kMRMediaRemoteNowPlayingInfoDuration") doubleValue];
            if (!isfinite(duration) || duration <= 0) exit(1);
            options[*option] = @(MIN(position, duration));
        }
        if (!path) {
            getPID(queue, ^(int latestPID) {
                if (latestPID != pid) exit(1);
                exit(send(action, options.count ? options : nil) ? 0 : 1);
            });
            return;
        }

        // Without the recording ID, a redirected command could affect another app.
        NSString *__unsafe_unretained *itemKey =
            (NSString *__unsafe_unretained *)dlsym(mediaRemote, "kMRMediaRemoteOptionNowPlayingContentItemID");
        MRSendToPlayer scopedSend = (MRSendToPlayer)dlsym(mediaRemote, "MRMediaRemoteSendCommandToPlayer");
        if (!scopedSend || !rawItem || !itemKey || !*itemKey) exit(1);
        options[*itemKey] = itemIdentifier(info);
        if (!scopedSend(action, options, path, 0, queue, ^(unsigned error, NSArray *responses) {
            exit(error == 0 && [responses containsObject:@0] ? 0 : 1);
        })) exit(1);
    };
    getPID(queue, ^(int currentPID) {
        if (currentPID == pid) {
            getInfo(queue, ^(NSDictionary *info) { deliver(info, nil); });
            return;
        }
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        if (!app || app.isTerminated || !rawBundle
            || ![app.bundleIdentifier isEqualToString:[NSString stringWithUTF8String:rawBundle]]) exit(1);
        id path = playerPath(pid, app.bundleIdentifier);
        MRReadPlayer read = (MRReadPlayer)dlsym(mediaRemote, "MRMediaRemoteGetNowPlayingInfoForPlayer");
        if (!path || !read) exit(1);
        read(path, NO, queue, ^(NSDictionary *info, CFTypeRef artwork) { deliver(info, path); });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), queue, ^{ exit(1); });
    CFRunLoopRun();
}
