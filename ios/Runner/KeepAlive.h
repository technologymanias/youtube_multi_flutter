//
//  KeepAlive.h
//  Runner
//
//  Silent keep-alive for long-running in-process upload queues.
//
//  WHY THIS EXISTS
//  ---------------
//  iOS suspends a process the moment it leaves the foreground unless it holds
//  a valid background mode. BGAppRefreshTask / BGProcessingTask /
//  background URLSession only fire in throttled, system-controlled windows, so
//  they cannot be relied on to drain a long-running, in-process upload queue.
//
//  The jailbreak-free trick used here is to keep the process out of the
//  suspended state by playing a *near-silent* looping tone under the `audio`
//  background mode. The tone is inaudible (1 LSB of amplitude) but is not
//  digital silence, so iOS counts it as real playback and never suspends us.
//
//  THIS IS A WORKAROUND, NOT AN OS-SANCTIONED BACKGROUND API.
//  It keeps the whole process awake, which costs noticeably more battery than
//  a stock app that is allowed to suspend. See BACKGROUND_KEEPALIVE.md at the
//  repo root for the tradeoffs, on-device settings, verification steps and
//  rollback.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Swizzles -[UIApplication applicationState] to always return
/// UIApplicationStateActive, so any upload code that pauses its queue when the
/// app is not "active" keeps draining.
///
/// MUST run before the first applicationState query (i.e. before the Flutter
/// engine and its plugins come up). It is installed in the dylib/app-image
/// constructor, which runs before main(); this function exists so AppDelegate
/// can reference it (guaranteeing the translation unit is linked) and so the
/// call can be made explicit and idempotent.
///
/// Safe to call repeatedly; only the first call does anything.
void KeepAliveInstallStateSwizzle(void);

/// Starts the silent keep-alive: writes the marker WAV, configures the audio
/// session, starts the looping player, arms the background task and begins the
/// heartbeat. Normally invoked ~2s after launch by the image constructor.
///
/// Safe to call repeatedly; only the first call does anything.
void KeepAliveStart(void);

NS_ASSUME_NONNULL_END
