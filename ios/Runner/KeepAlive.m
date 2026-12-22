//
//  KeepAlive.m
//  Runner
//
//  Silent keep-alive: a near-silent looping tone under the `audio` background
//  mode, so iOS never suspends the process and the in-process upload queue
//  keeps draining in the background.
//
//  See KeepAlive.h for the why, and BACKGROUND_KEEPALIVE.md at the repo root
//  for the tradeoffs, on-device settings, verification steps and rollback.
//

#import "KeepAlive.h"

#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <math.h>
#import <objc/runtime.h>

#pragma mark - Logging

// Unique prefix so Console.app can filter this component out of the noise.
#define KA_LOG(fmt, ...) NSLog(@"[KeepAlive] " fmt, ##__VA_ARGS__)

#pragma mark - Tunables

// The tone. 4 s of a 100 Hz sine whose peak is a single LSB of a 16-bit sample
// (1/32767 of full scale): inaudible, but not digital silence, so iOS counts
// it as real playback rather than an idle session.
static const double kKASampleRate = 44100.0;
static const double kKAToneSeconds = 4.0;
static const double kKAToneFrequencyHz = 100.0;
static const int16_t kKAToneAmplitudeLSB = 1;

// Liveness probes.
static const NSTimeInterval kKAHeartbeatInterval = 10.0;
static NSString *const kKAToneFileName = @"keepalive_tone.wav";
static NSString *const kKAHeartbeatFileName = @"keepalive_heartbeat.txt";

// The constructor waits this long before touching AVAudioSession, so UIKit and
// the Flutter engine have finished coming up. Nothing here needs a user tap.
static const NSTimeInterval kKAStartupDelay = 2.0;

#pragma mark - State

// Original -[UIApplication applicationState] IMP, kept so the heartbeat can
// report the *real* state even though the swizzled getter lies (see below).
static IMP gOriginalAppStateIMP = NULL;
static BOOL gSwizzled = NO;

static BOOL gStarted = NO;
static BOOL gToneReady = NO;

static AVAudioSession *gSession = nil;
static AVAudioPlayer *gPlayer = nil;

static UIBackgroundTaskIdentifier gBackgroundTask;
// Tracked separately from the identifier: UIBackgroundTaskInvalid is an
// extern const in current SDKs, so it cannot initialise a static.
static BOOL gBackgroundTaskActive = NO;
static NSTimer *gHeartbeatTimer = nil;

#pragma mark - applicationState swizzle

// The neutralised getter. Upload code that gates its queue on
// -[UIApplication applicationState] must keep draining while we are kept
// alive by the silent tone, so it always sees UIApplicationStateActive.
static UIApplicationState KAAppStateOverride(id self, SEL _cmd) {
    return UIApplicationStateActive;
}

void KeepAliveInstallStateSwizzle(void) {
    if (gSwizzled) return;

    Method method = class_getInstanceMethod([UIApplication class],
                                             @selector(applicationState));
    if (method == NULL) {
        KA_LOG("swizzle skipped: -[UIApplication applicationState] not found");
        return;
    }

    // Saved first: the heartbeat reads the true state through it.
    gOriginalAppStateIMP = method_getImplementation(method);
    method_setImplementation(method, (IMP)KAAppStateOverride);
    gSwizzled = YES;

    KA_LOG("swizzled -[UIApplication applicationState] -> always active");
}

// The state UIKit would have reported, bypassing the swizzle.
static UIApplicationState KARealAppState(void) {
    if (gOriginalAppStateIMP == NULL) return UIApplicationStateActive;
    UIApplication *app = [UIApplication sharedApplication];
    if (app == nil) return UIApplicationStateActive;
    return ((UIApplicationState(*)(id, SEL))gOriginalAppStateIMP)(
        app, @selector(applicationState));
}

static NSString *KAStateName(UIApplicationState state) {
    switch (state) {
        case UIApplicationStateActive:     return @"active";
        case UIApplicationStateInactive:   return @"inactive";
        case UIApplicationStateBackground: return @"background";
    }
    return @"unknown";
}

#pragma mark - Paths

static NSString *KAPathFor(NSString *fileName) {
    // NSTemporaryDirectory() is the app container's tmp/, which is exactly
    // where `devicectl ... --subdirectory tmp` looks during verification.
    return [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];
}

#pragma mark - Tone generation

static void KAPutU16(NSMutableData *data, uint16_t value) {
    uint8_t bytes[2] = {(uint8_t)(value & 0xFF), (uint8_t)((value >> 8) & 0xFF)};
    [data appendBytes:bytes length:2];
}

static void KAPutU32(NSMutableData *data, uint32_t value) {
    uint8_t bytes[4] = {
        (uint8_t)(value & 0xFF),
        (uint8_t)((value >> 8) & 0xFF),
        (uint8_t)((value >> 16) & 0xFF),
        (uint8_t)((value >> 24) & 0xFF),
    };
    [data appendBytes:bytes length:4];
}

static void KAPutTag(NSMutableData *data, const char *tag) {
    [data appendBytes:tag length:4];
}

// 4 s mono 16-bit PCM WAV: a 100 Hz sine quantised to -1/0/+1 LSB.
static NSData *KAGenerateToneWAV(void) {
    const uint32_t sampleRate = (uint32_t)kKASampleRate;
    const uint16_t channels = 1;
    const uint16_t bitsPerSample = 16;
    const uint32_t frameCount = (uint32_t)(kKASampleRate * kKAToneSeconds);
    const uint32_t dataBytes =
        frameCount * channels * (bitsPerSample / 8);

    NSMutableData *wav = [NSMutableData dataWithCapacity:44 + dataBytes];

    // RIFF header.
    KAPutTag(wav, "RIFF");
    KAPutU32(wav, 36 + dataBytes);
    KAPutTag(wav, "WAVE");

    // fmt chunk (PCM).
    KAPutTag(wav, "fmt ");
    KAPutU32(wav, 16);
    KAPutU16(wav, 1);  // audioFormat = PCM
    KAPutU16(wav, channels);
    KAPutU32(wav, sampleRate);
    KAPutU32(wav, sampleRate * channels * (bitsPerSample / 8));
    KAPutU16(wav, channels * (bitsPerSample / 8));
    KAPutU16(wav, bitsPerSample);

    // data chunk.
    KAPutTag(wav, "data");
    KAPutU32(wav, dataBytes);

    NSMutableData *pcm = [NSMutableData dataWithLength:dataBytes];
    int16_t *samples = (int16_t *)pcm.mutableBytes;
    for (uint32_t i = 0; i < frameCount; i++) {
        double t = (double)i / kKASampleRate;
        double sine = sin(2.0 * M_PI * kKAToneFrequencyHz * t);
        // Quantise to +/- one LSB. Most samples land on 0, enough land on
        // +/-1 that the stream is unambiguously not digital silence.
        samples[i] = (int16_t)lround(sine * (double)kKAToneAmplitudeLSB);
    }
    [wav appendData:pcm];

    return wav;
}

// Writes the marker file and hands back the bytes to play. Also doubles as
// the "did the component actually load?" probe: if tmp/keepalive_tone.wav is
// missing after first launch, this code never ran.
static NSData *KAToneData(void) {
    NSString *path = KAPathFor(kKAToneFileName);
    NSFileManager *fm = [NSFileManager defaultManager];

    // iOS purges tmp/ under pressure, so a missing file is normal after a
    // while — regenerate rather than giving up on playback.
    NSData *existing = [NSData dataWithContentsOfFile:path];
    if (existing.length > 44) return existing;

    NSData *generated = KAGenerateToneWAV();
    if (![generated writeToFile:path atomically:YES]) {
        KA_LOG("failed to write marker file %@", path);
    } else if (fm == nil || ![fm fileExistsAtPath:path]) {
        KA_LOG("marker file missing after write: %@", path);
    } else {
        KA_LOG("marker file ready: %@", path);
    }
    return generated;
}

#pragma mark - Playback

// Brings the session up and makes sure the tone is looping. Called on launch
// and again from every lifecycle/interruption notification we observe, so a
// dropped player can never leave the process unsupervised.
static void KAEnsurePlayback(void) {
    if (!gToneReady) return;

    NSError *error = nil;

    if (gSession == nil) gSession = [AVAudioSession sharedInstance];

    // Playback category is what grants background execution under the `audio`
    // background mode. MixWithOthers keeps us from ever stealing the audio
    // session from the user's own music.
    [gSession setCategory:AVAudioSessionCategoryPlayback
              withOptions:AVAudioSessionCategoryOptionMixWithOthers
                    error:&error];
    if (error != nil) {
        KA_LOG("setCategory failed: %@", error);
        error = nil;
    }

    [gSession setActive:YES error:&error];
    if (error != nil) {
        KA_LOG("setActive failed: %@", error);
        error = nil;
    }

    if (gPlayer == nil) {
        NSData *tone = KAToneData();
        gPlayer = [[AVAudioPlayer alloc] initWithData:tone error:&error];
        if (gPlayer == nil || error != nil) {
            KA_LOG("AVAudioPlayer init failed: %@", error);
            gPlayer = nil;
            return;
        }
        gPlayer.numberOfLoops = -1;  // loop forever
        gPlayer.volume = 1.0;
        [gPlayer prepareToPlay];
        KA_LOG("AVAudioPlayer created (%.1fs, loops forever)",
               gPlayer.duration);
    }

    if (!gPlayer.isPlaying) {
        [gPlayer play];
        KA_LOG("playback started: isPlaying=%d", gPlayer.isPlaying);
    }
}

#pragma mark - Background task

// Ends any task we still hold, then arms a fresh one. Called on every entry
// into the background so the task is always named after the app and always
// has a live expiration handler.
static void KABeginBackgroundTask(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (app == nil) return;

    if (gBackgroundTaskActive) {
        [app endBackgroundTask:gBackgroundTask];
        gBackgroundTaskActive = NO;
    }

    NSDictionary *info = [NSBundle mainBundle].infoDictionary;
    NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"]
                     ?: @"keepalive";

    UIBackgroundTaskIdentifier task =
        [app beginBackgroundTaskWithName:name expirationHandler:^{
            KA_LOG("background task expired — releasing it and re-arming");
            // Release the expired task before arming the next one, or every
            // expiry leaks an outstanding assertion. Main queue because the
            // handler must not touch UIApplication off it, and because the
            // old task has to be ended before the new one begins.
            dispatch_async(dispatch_get_main_queue(), ^{
                if (gBackgroundTaskActive) {
                    [app endBackgroundTask:gBackgroundTask];
                }
                gBackgroundTaskActive = NO;
                KABeginBackgroundTask();
            });
        }];

    gBackgroundTask = task;
    gBackgroundTaskActive = (task != UIBackgroundTaskInvalid);
    KA_LOG("background task armed: %@ (id=%lu)", name, (unsigned long)task);
}

static void KAEndBackgroundTask(void) {
    if (!gBackgroundTaskActive) return;
    UIApplication *app = [UIApplication sharedApplication];
    if (app != nil) [app endBackgroundTask:gBackgroundTask];
    KA_LOG("background task ended (id=%lu)", (unsigned long)gBackgroundTask);
    gBackgroundTaskActive = NO;
}

#pragma mark - Heartbeat

// Rewritten every 10s. If its mtime stops advancing while the app is
// backgrounded, iOS suspended the process and the keep-alive failed.
static void KAWriteHeartbeat(void) {
    static NSDateFormatter *iso = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        iso = [[NSDateFormatter alloc] init];
        iso.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        iso.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
        iso.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    });

    NSDate *now = [NSDate date];
    BOOL playing = gPlayer != nil && gPlayer.isPlaying;
    UIApplicationState realState = KARealAppState();
    // Queried through the *current* getter, so this field is evidence rather
    // than an assumption: it reads "active" while realAppState reads
    // "background" only if the swizzle is genuinely installed and observed.
    UIApplicationState reportedState =
        [UIApplication sharedApplication] != nil
            ? [UIApplication sharedApplication].applicationState
            : UIApplicationStateActive;

    NSString *line = [NSString stringWithFormat:
        @"ts=%@ epoch=%.0f isPlaying=%d realAppState=%@ reportedAppState=%@ "
        @"swizzled=%d backgroundTask=%d toneReady=%d\n",
        [iso stringFromDate:now],
        now.timeIntervalSince1970,
        playing,
        KAStateName(realState),
        KAStateName(reportedState),
        gSwizzled ? 1 : 0,
        gBackgroundTaskActive ? 1 : 0,
        gToneReady ? 1 : 0];

    NSError *error = nil;
    BOOL ok = [line writeToFile:KAPathFor(kKAHeartbeatFileName)
                     atomically:YES
                       encoding:NSUTF8StringEncoding
                          error:&error];
    if (!ok) KA_LOG("heartbeat write failed: %@", error);
}

static void KAStartHeartbeat(void) {
    if (gHeartbeatTimer != nil) return;

    // Common modes so a scroll in progress (UITrackingRunLoopMode) cannot
    // stall the probe, and so it keeps firing with the screen locked.
    gHeartbeatTimer = [NSTimer timerWithTimeInterval:kKAHeartbeatInterval
                                             repeats:YES
                                               block:^(NSTimer *timer) {
        KAWriteHeartbeat();
    }];
    [[NSRunLoop mainRunLoop] addTimer:gHeartbeatTimer
                              forMode:NSRunLoopCommonModes];
    KA_LOG("heartbeat every %.0fs -> %@", kKAHeartbeatInterval,
           KAPathFor(kKAHeartbeatFileName));
}

#pragma mark - Notifications

static void KAReestablish(NSString *reason) {
    KA_LOG("re-establishing playback (%@)", reason);
    KAEnsurePlayback();
}

static void KAInstallObservers(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
        NSOperationQueue *main = [NSOperationQueue mainQueue];

        // Foreground/background transitions: re-establish playback, and keep
        // the background task in step with where the app actually is.
        [center addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil
                             queue:main
                        usingBlock:^(NSNotification *note) {
            KAEndBackgroundTask();
            KAReestablish(@"didBecomeActive");
        }];

        [center addObserverForName:UIApplicationWillEnterForegroundNotification
                            object:nil
                             queue:main
                        usingBlock:^(NSNotification *note) {
            KAReestablish(@"willEnterForeground");
        }];

        [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                            object:nil
                             queue:main
                        usingBlock:^(NSNotification *note) {
            KABeginBackgroundTask();
            KAReestablish(@"didEnterBackground");
        }];

        // Audio interruptions (phone call, Siri, another app taking the
        // session): restart as soon as the system says we may resume.
        [center addObserverForName:AVAudioSessionInterruptionNotification
                            object:nil
                             queue:main
                        usingBlock:^(NSNotification *note) {
            NSNumber *typeValue =
                note.userInfo[AVAudioSessionInterruptionTypeKey];
            AVAudioSessionInterruptionType type =
                (AVAudioSessionInterruptionType)typeValue.unsignedIntegerValue;
            if (type == AVAudioSessionInterruptionTypeBegan) {
                KA_LOG("audio session interruption began");
                return;
            }
            NSNumber *optionValue =
                note.userInfo[AVAudioSessionInterruptionOptionKey];
            AVAudioSessionInterruptionOptions options =
                (AVAudioSessionInterruptionOptions)optionValue.unsignedIntegerValue;
            if (options & AVAudioSessionInterruptionOptionShouldResume) {
                KAReestablish(@"interruptionEnded+shouldResume");
            } else {
                KA_LOG("audio session interruption ended (no resume flag)");
            }
        }];

        // Media services died/reset (audio daemon restart): the player object
        // is dead with them, so drop it and build a fresh one.
        [center addObserverForName:AVAudioSessionMediaServicesWereResetNotification
                            object:nil
                             queue:main
                        usingBlock:^(NSNotification *note) {
            KA_LOG("media services were reset — recreating player");
            gPlayer = nil;
            gSession = nil;
            KAEnsurePlayback();
        }];
    });
}

#pragma mark - Entry points

void KeepAliveStart(void) {
    if (gStarted) return;
    gStarted = YES;

    KA_LOG("starting (bundle %@, tmp %@)",
           [NSBundle mainBundle].bundleIdentifier, NSTemporaryDirectory());

    // Marker file first: its presence proves this component loaded, even if
    // audio later fails for some unrelated reason.
    KAToneData();
    gToneReady = YES;

    KAEnsurePlayback();
    KAInstallObservers();
    KAStartHeartbeat();
    KAWriteHeartbeat();

    // The app is foreground at this point; the task is armed on the first
    // didEnterBackground, and re-armed by its own expiration handler.
    KA_LOG("ready — tone looping=%d", gPlayer != nil && gPlayer.isPlaying);
}

// Runs when the image loads, before main() — i.e. before the Flutter engine,
// its plugins, or any upload code gets a chance to query applicationState.
__attribute__((constructor))
static void KeepAliveConstructor(void) {
    // The swizzle goes in FIRST. Everything else can wait the couple of
    // seconds it takes UIKit to finish coming up; this cannot.
    KeepAliveInstallStateSwizzle();

    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kKAStartupDelay * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            KeepAliveStart();
        });
}
