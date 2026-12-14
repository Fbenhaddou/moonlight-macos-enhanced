//
//  MLAdaptiveBitrateController.m
//  Moonlight for macOS
//

#import "MLAdaptiveBitrateController.h"
#import "HttpManager.h"

// The session must be RUNNING on the host before /api/abr accepts a client.
static const int64_t kStartDelaySeconds = 3;
static const int kEnableRetryIntervalTicks = 5;
// After this many attempts the retries slow down instead of stopping: the host answers 400 "No active streaming
// session" while a session restarts (reconnect, resolution change) and accepts the client again later.
static const int kFastEnableAttempts = 10;
static const int kSlowEnableRetryIntervalTicks = 30;
static const int kSummaryIntervalTicks = 10;
static const NSTimeInterval kRequestTimeoutSec = 3;

static const int kBalancedMinFloorKbps = 3000;
static const double kBalancedMinFraction = 0.3;
static const double kBalancedMaxMultiplier = 2.0;
static const int kAbsoluteMaxKbps = 150000;

@implementation MLAdaptiveBitrateController {
    HttpManager *_http;
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    int _initialKbps;
    int _minKbps;
    int _maxKbps;

    // Only touched on _queue.
    BOOL _stopped;
    // Set on any thread by stop/stopForReconnect: a tick that is already waiting on the host does nothing more.
    volatile int _cancelled;
    BOOL _serverEnabled;
    int _enableAttempts;
    int _ticksSinceEnableAttempt;
    int _ticksSinceSummary;
    int _currentKbps;

    NSLock *_statsLock;
    BOOL _hasStats;
    double _packetLoss;
    double _rttMs;
    double _decodeFps;
    int _droppedFrames;
}

- (instancetype)initWithHttpManager:(HttpManager *)httpManager
                 initialBitrateKbps:(int)initialBitrateKbps
                        ceilingKbps:(int)ceilingKbps {
    self = [super init];
    if (self) {
        _http = httpManager;
        _queue = dispatch_queue_create("moonlight.abr", DISPATCH_QUEUE_SERIAL);
        _statsLock = [[NSLock alloc] init];
        _initialKbps = initialBitrateKbps;
        _currentKbps = initialBitrateKbps;

        // "balanced" preset, matching the Android client.
        _maxKbps = MIN(kAbsoluteMaxKbps, (int)(initialBitrateKbps * kBalancedMaxMultiplier));
        if (ceilingKbps > 0) {
            _maxKbps = MIN(_maxKbps, MAX(ceilingKbps, initialBitrateKbps));
        }
        _minKbps = MIN(initialBitrateKbps, MAX(kBalancedMinFloorKbps, (int)(initialBitrateKbps * kBalancedMinFraction)));
        _maxKbps = MAX(_maxKbps, _minKbps);
    }
    return self;
}

- (void)updatePacketLossPercent:(double)packetLossPercent
                          rttMs:(double)rttMs
                      decodeFps:(double)decodeFps
                  droppedFrames:(int)droppedFrames {
    [_statsLock lock];
    _hasStats = YES;
    _packetLoss = packetLossPercent;
    _rttMs = rttMs;
    _decodeFps = decodeFps;
    _droppedFrames = droppedFrames;
    [_statsLock unlock];
}

// Every controller that was started and not stopped, weakly. A controller of an earlier stream that nobody stopped
// (a reconnect path that missed it, a stream window replaced by another) kept polling: three ran side by side after
// reconnects in the 1.3.9 logs, each reporting its own stale stats.
static NSHashTable<MLAdaptiveBitrateController *> *MLLiveAbrControllers(void) {
    static NSHashTable *table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ table = [NSHashTable weakObjectsHashTable]; });
    return table;
}

- (void)start {
    NSArray<MLAdaptiveBitrateController *> *others = nil;
    NSHashTable *live = MLLiveAbrControllers();
    @synchronized (live) {
        others = live.allObjects;
        [live addObject:self];
    }
    for (MLAdaptiveBitrateController *other in others) {
        if (other != self && (self.hostKey.length == 0 || other.hostKey.length == 0 || [other.hostKey isEqualToString:self.hostKey])) {
            Log(LOG_W, @"[abr] a controller of an earlier stream was still running; stopping it");
            [other stopForReconnect];
        }
    }
    dispatch_async(_queue, ^{
        if (self->_timer != nil || self->_stopped) {
            return;
        }

        NSInteger status = 0;
        NSDictionary *caps = [self->_http sunshineAPIRequestWithPath:@"/api/abr/capabilities" method:@"GET" body:nil timeout:kRequestTimeoutSec httpStatus:&status];
        BOOL supported = status == 200 && [caps[@"supported"] boolValue];
        Log(LOG_I, @"[abr] capabilities status=%ld supported=%d version=%@ hostMaxKbps=%@ llm=%d",
            (long)status, supported, caps[@"version"], caps[@"hostMaxBitrate"], [caps[@"llmEnabled"] boolValue]);
        if (!supported) {
            Log(LOG_I, @"[abr] host does not offer adaptive bitrate; leaving the bitrate fixed");
            [self->_http invalidateSunshineAPISession];
            return;
        }

        self->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_queue);
        dispatch_source_set_timer(self->_timer,
                                  dispatch_time(DISPATCH_TIME_NOW, kStartDelaySeconds * NSEC_PER_SEC),
                                  NSEC_PER_SEC, NSEC_PER_SEC / 10);
        dispatch_source_set_event_handler(self->_timer, ^{ [self tick]; });
        dispatch_resume(self->_timer);
    });
}

- (void)stop {
    [self stopNotifyingHost:YES];
}

- (void)stopForReconnect {
    [self stopNotifyingHost:NO];
}

- (void)stopNotifyingHost:(BOOL)notifyHost {
    __atomic_store_n(&_cancelled, 1, __ATOMIC_RELEASE);
    NSHashTable *live = MLLiveAbrControllers();
    @synchronized (live) {
        [live removeObject:self];
    }
    dispatch_async(_queue, ^{
        if (self->_stopped) {
            return;
        }
        self->_stopped = YES;
        if (self->_timer != nil) {
            dispatch_source_cancel(self->_timer);
            self->_timer = nil;
        }
        if (self->_serverEnabled && notifyHost) {
            // Best effort; the session is usually already gone by now.
            NSInteger status = 0;
            [self->_http sunshineAPIRequestWithPath:@"/api/abr" method:@"POST" body:@{ @"enabled": @NO } timeout:2 httpStatus:&status];
            Log(LOG_I, @"[abr] disabled status=%ld lastBitrate=%dkbps initial=%dkbps", (long)status, self->_currentKbps, self->_initialKbps);
        } else if (self->_serverEnabled) {
            Log(LOG_I, @"[abr] stopped for reconnect lastBitrate=%dkbps initial=%dkbps (host not told)", self->_currentKbps, self->_initialKbps);
        }
        [self->_http invalidateSunshineAPISession];
    });
}

- (BOOL)isCancelled {
    return __atomic_load_n(&_cancelled, __ATOMIC_ACQUIRE) != 0;
}

- (void)tick {
    if (_stopped || [self isCancelled]) {
        return;
    }

    if (!_serverEnabled) {
        const int interval = _enableAttempts >= kFastEnableAttempts ? kSlowEnableRetryIntervalTicks : kEnableRetryIntervalTicks;
        if (_enableAttempts > 0 && ++_ticksSinceEnableAttempt < interval) {
            return;
        }
        _ticksSinceEnableAttempt = 0;
        _enableAttempts++;
        [self enableOnHost];
        return;
    }

    [_statsLock lock];
    BOOL hasStats = _hasStats;
    double loss = _packetLoss, rtt = _rttMs, fps = _decodeFps;
    int dropped = _droppedFrames;
    [_statsLock unlock];
    if (!hasStats) {
        return;
    }

    NSInteger status = 0;
    NSDictionary *response = [_http sunshineAPIRequestWithPath:@"/api/abr/feedback" method:@"POST" body:@{
        @"packetLoss": @(loss),
        @"rttMs": @(rtt),
        @"decodeFps": @(fps),
        @"droppedFrames": @(dropped),
        @"currentBitrate": @(_currentKbps),
    } timeout:kRequestTimeoutSec httpStatus:&status];

    if ([self isCancelled]) {
        return;
    }
    if (status != 200) {
        NSString *error = [response[@"error"] isKindOfClass:[NSString class]] ? response[@"error"] : @"";
        Log(LOG_W, @"[abr] feedback failed status=%ld error=%@", (long)status, error);
        if (status == 400) {
            // The host forgot the session (e.g. after a restart of the stream); enable again.
            _serverEnabled = NO;
            _enableAttempts = 0;
            _ticksSinceEnableAttempt = 0;
        }
        return;
    }

    NSNumber *newBitrate = response[@"newBitrate"];
    BOOL applied = [response[@"bitrateApplied"] boolValue];
    if ([newBitrate isKindOfClass:[NSNumber class]] && newBitrate.intValue > 0 && newBitrate.intValue != _currentKbps) {
        Log(LOG_I, @"[abr] bitrate %d -> %dkbps applied=%d reason=%@ (loss=%.2f%% rtt=%.0fms fps=%.1f drop=%d)",
            _currentKbps, newBitrate.intValue, applied, response[@"reason"], loss, rtt, fps, dropped);
        if (applied) {
            _currentKbps = newBitrate.intValue;
        }
        _ticksSinceSummary = 0;
    } else if (++_ticksSinceSummary >= kSummaryIntervalTicks) {
        _ticksSinceSummary = 0;
        Log(LOG_I, @"[abr] steady bitrate=%dkbps loss=%.2f%% rtt=%.0fms fps=%.1f drop=%d reason=%@",
            _currentKbps, loss, rtt, fps, dropped, response[@"reason"]);
    }
}

- (void)enableOnHost {
    NSInteger status = 0;
    NSDictionary *response = [_http sunshineAPIRequestWithPath:@"/api/abr" method:@"POST" body:@{
        @"enabled": @YES,
        @"mode": @"balanced",
        @"minBitrate": @(_minKbps),
        @"maxBitrate": @(_maxKbps),
    } timeout:kRequestTimeoutSec httpStatus:&status];

    if ([self isCancelled]) {
        // stopped while the request was out (a reconnect): the new stream's controller sets its own range
        return;
    }
    if (status == 200 && [response[@"success"] boolValue]) {
        _serverEnabled = YES;
        // The host may have lowered the range or the active bitrate to its own cap.
        NSNumber *initial = response[@"initialBitrate"];
        if ([initial isKindOfClass:[NSNumber class]] && initial.intValue > 0) {
            _currentKbps = initial.intValue;
        }
        Log(LOG_I, @"[abr] enabled mode=balanced range=%d-%dkbps hostRange=%@-%@kbps hostMax=%@kbps initial=%dkbps capped=%d applied=%d attempt=%d",
            _minKbps, _maxKbps, response[@"minBitrate"], response[@"maxBitrate"], response[@"hostMaxBitrate"],
            _currentKbps, [response[@"maxBitrateCapped"] boolValue], [response[@"bitrateApplied"] boolValue], _enableAttempts);
        return;
    }

    if (_enableAttempts <= kFastEnableAttempts || (_enableAttempts % 10) == 0) {
        Log(LOG_W, @"[abr] enable failed status=%ld attempt=%d error=%@",
            (long)status, _enableAttempts, response[@"error"]);
    }
    if (_enableAttempts == kFastEnableAttempts) {
        Log(LOG_W, @"[abr] still not accepted after %d attempts; retrying every %ds for the rest of the stream",
            kFastEnableAttempts, kSlowEnableRetryIntervalTicks);
    }
}

@end
