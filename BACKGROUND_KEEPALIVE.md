# iOS Background Keep-Alive (silent audio)

> **What this is:** a workaround that stops iOS suspending the app when the user
> backgrounds it or locks the screen, so the in-process upload queue keeps
> draining.
>
> **What this is not:** an OS-sanctioned background API. It keeps the *whole
> process* awake instead of letting it suspend, which costs noticeably more
> battery than a stock app. Read [Tradeoffs, caveats and rollback](#tradeoffs-caveats-and-rollback)
> before shipping it.

---

## Root cause

iOS suspends any process that leaves the foreground unless it holds a valid
background mode. The sanctioned mechanisms are not a fit here:

| Mechanism | Why it doesn't solve this |
|---|---|
| `BGAppRefreshTask` | Throttled, system-controlled windows — not a long-running in-process loop |
| `BGProcessingTask` | Same, plus it is expected to be short and cancellable |
| Background `URLSession` | Only helps work handed to the system; this queue is driven by Dart timers and microtasks in the app's own isolate |

The upload funnel lives entirely in the Flutter isolate:
`UploadScheduler` → `claimNext()` → `_processNextIfNeeded()`
(`lib/pages/upload_queue_page.dart`). It self-perpetuates through
`notifyListeners` → `_onSchedulerChanged` → `scheduleMicrotask`. None of that
code pauses on lifecycle — **the process simply stops running**, and every Dart
timer stops with it.

The jailbreak-free fix is to keep the process out of the suspended state by
playing a *near-silent* looping tone under the `audio` background mode.

---

## What changed

| File | Change |
|---|---|
| `ios/Runner/Info.plist` | `UIBackgroundModes` → `audio` (added; any existing modes are kept) |
| `ios/Runner/KeepAlive.h` | Public surface: `KeepAliveInstallStateSwizzle()`, `KeepAliveStart()` |
| `ios/Runner/KeepAlive.m` | The component: tone, session, swizzle, background task, notifications, probes, constructor |
| `ios/Runner/Runner-Bridging-Header.h` | Imports `KeepAlive.h` so Swift can see it |
| `ios/Runner/AppDelegate.swift` | References `KeepAliveInstallStateSwizzle()` so the linker can never dead-strip the constructor's translation unit |
| `ios/Runner.xcodeproj/project.pbxproj` | `KeepAlive.m` added to the Runner target's Sources |

No Dart changes were needed: the queue already runs unconditionally, so the
native keep-alive + state swizzle is the whole fix.

---

## How it works

### 1. The `audio` background mode

`Info.plist`:

```xml
<key>UIBackgroundModes</key>
<array>
    <string>audio</string>
</array>
```

This is what grants the process the right to keep running while audio plays.

### 2. The silent tone

`KeepAlive.m` generates a 4 s mono 16-bit WAV at launch — 100 Hz sine, peak
quantised to **±1 LSB** (1/32767 of full scale):

* inaudible to the user;
* **not** digital silence (66.7 % of samples are non-zero), so iOS counts it as
  real playback rather than an idle session.

Played through `AVAudioPlayer` with `numberOfLoops = -1` (loop forever).

The session is configured exactly as required:

```objc
AVAudioSessionCategoryPlayback
options: AVAudioSessionCategoryOptionMixWithOthers   // never interrupts the user's own music
[session setActive:YES error:&error];
```

### 3. The `applicationState` swizzle — installed first

Upload code that gates its queue on `- [UIApplication applicationState]` would
otherwise see `background` and stop. The getter is replaced via
`objc/runtime`'s `method_setImplementation` so it always answers
`UIApplicationStateActive`.

This runs **in the constructor, before `main()`**, i.e. before the Flutter
engine, its plugins, or any upload code can query the state:

```objc
__attribute__((constructor))
static void KeepAliveConstructor(void) {
    KeepAliveInstallStateSwizzle();          // FIRST — no delay
    dispatch_after(<2 s on main queue>,
                   ^{ KeepAliveStart(); });   // everything else waits for UIKit
}
```

`AppDelegate.application(_:didFinishLaunchingWithOptions:)` calls
`KeepAliveInstallStateSwizzle()` again as its first statement. It is idempotent,
and the hard reference guarantees `KeepAlive.o` is linked (so the constructor is
always registered in `__DATA_CONST,__mod_init_func`).

The *original* IMP is kept so the heartbeat can still report the true state —
the swizzle lies to callers, not to the probe.

### 4. Background task

Armed on `UIApplicationDidEnterBackgroundNotification`, named after the app
(`CFBundleDisplayName`). Its expiration handler re-arms itself from the main
queue, bridging the gap between one task window and the next. Ended again on
`didBecomeActive`.

### 5. Re-establish hooks

Playback is re-established from:

* `UIApplicationDidBecomeActiveNotification`
* `UIApplicationWillEnterForegroundNotification`
* `UIApplicationDidEnterBackgroundNotification` (also arms the background task)
* `AVAudioSessionInterruptionNotification` — begin (logged) and end
  (re-established when the `ShouldResume` flag is set)
* `AVAudioSessionMediaServicesWereResetNotification` — player and session are
  dropped to `nil` and rebuilt from scratch

---

## Liveness probes

Both files land in the app container's `tmp/`, so they are verifiable without
reading console logs.

### Marker file — proves the component loaded

`tmp/keepalive_tone.wav` (352 844 bytes = 44-byte header + 4 s × 44 100 Hz × 2)
is written ~2 s after launch. If it is missing after first launch, the code
never ran.

### Heartbeat — proves the process was not suspended

`tmp/keepalive_heartbeat.txt` is rewritten **every 10 s**. Its `mtime` is the
signal: **if it stops advancing while the app is backgrounded, iOS suspended the
process and the keep-alive failed.**

Format:

```
ts=2026-11-24T14:34:33Z epoch=1795530873 isPlaying=1 realAppState=background reportedAppState=active swizzled=1 backgroundTask=1 toneReady=1
```

| Field | Meaning |
|---|---|
| `ts` / `epoch` | UTC timestamp of this tick |
| `isPlaying` | `AVAudioPlayer.isPlaying` — must stay `1` |
| `realAppState` | True UIKit state, read through the saved original IMP |
| `reportedAppState` | What the *current* getter returns — `active` while `realAppState` is `background` proves the swizzle is installed and observed |
| `swizzled` | `1` once `method_setImplementation` succeeded |
| `backgroundTask` | `1` while a `UIBackgroundTask` is held |
| `toneReady` | `1` once the tone has been generated |

### Logs

Every message is prefixed `[KeepAlive]` so Console.app can filter on it.

---

## Verification

### 1. On-device: did the marker land?

```sh
xcrun devicectl device info files --device <UDID> --domain-type appDataContainer \
  --domain-identifier <bundle-id> --subdirectory tmp | grep -i keepalive
```

Expect `keepalive_tone.wav` and `keepalive_heartbeat.txt`.

### 2. On-device: does it survive backgrounding?

1. Background the app → the lock screen / control centre should show a blank
   media-player card (the silent audio).
2. Wait **2+ minutes**.
3. Re-check `keepalive_heartbeat.txt` — its `mtime` must still be advancing and
   `isPlaying` must be `1`.
4. The queue must have drained in the meantime.

### 3. Reading logs

**Do not use `log stream`** — it cannot see iPhone processes on
Apple-Silicon-paired devices. Read device logs in **Console.app** instead and
filter on `KeepAlive`.

### 4. Simulator (what was validated when this was written)

```sh
flutter build ios --simulator --debug
xcrun simctl boot <UDID>
xcrun simctl install booted build/ios/iphonesimulator/Runner.app
xcrun simctl launch  booted com.harlogs.youtubemulti
```

Observed behaviour:

```
20:01:50 [KeepAlive] swizzled -[UIApplication applicationState] -> always active
20:01:52 [KeepAlive] starting (bundle com.harlogs.youtubemulti, ...)      ← +2.4 s, the ~2 s schedule
20:01:52 [KeepAlive] marker file ready: .../tmp/keepalive_tone.wav
20:01:53 [KeepAlive] AVAudioPlayer created (4.0s, loops forever)
20:01:53 [KeepAlive] playback started: isPlaying=1
20:01:53 [KeepAlive] heartbeat every 10s -> .../tmp/keepalive_heartbeat.txt
20:04:24 [KeepAlive] background task armed: Backup (id=9)
20:04:24 [KeepAlive] re-establishing playback (didEnterBackground)
20:05:15 [KeepAlive] re-establishing playback (willEnterForeground)
20:05:15 [KeepAlive] background task ended (id=9)
20:05:15 [KeepAlive] re-establishing playback (didBecomeActive)
```

and the heartbeat while backgrounded:

```
realAppState=background reportedAppState=active swizzled=1 backgroundTask=1 toneReady=1
```

That single line is the whole mechanism working: UIKit thinks *background*, the
swizzled getter says *active*, the task is held, and the tone is still playing.

---

## On-device settings (required)

| Setting | Path | Why |
|---|---|---|
| Background App Refresh **ON** | Settings → General → Background App Refresh → \<app\> (and the top-level switch) | Otherwise iOS is free to freeze it |
| Low Power Mode **OFF** | Settings → Battery | It freezes background processing outright |
| Location = **Always** | Settings → Privacy → Location Services → \<app\> | Only if you also use a location-based background wake |
| Never force-quit | App switcher swipe-up | Kills the queue dead until the app is reopened — the keep-alive cannot survive it |

---

## Packaging notes

This implementation is **compiled into the app**, so a normal
`flutter build ipa` already carries it — including the re-signed IPA, as long
as `UIBackgroundModes → audio` survives the re-sign. The notes below apply only
if you instead inject `KeepAlive.m` as a dylib into an already-signed app via
Sideloadly / a Cydia deb.

- Pack the deb as **gzip** (`control.tar.gz` / `data.tar.gz`), **not xz** — xz
  debs get skipped.
- The dylib **must** have an `LC_CODE_SIGNATURE` (ad-hoc sign it) and an
  `LC_ID_DYLIB` set to `@rpath/Name.dylib`. A bare `Name.dylib` id causes it to
  be skipped.
- Give each dylib a **non-byte-identical** Filter plist, or Sideloadly dedups on
  identical filters and reports *"Found duplicate dylib"*.
- If only one dylib per deb gets injected, **merge the keep-alive into the
  existing dylib** rather than shipping a second one.
- The constructor timing is identical for an injected dylib: dyld runs
  `__attribute__((constructor))` before `main()`, so no tap and no AppDelegate
  hook is needed.

---

## Tradeoffs, caveats and rollback

- **Battery cost is real.** The process stays awake instead of suspending, so
  background drain is noticeably higher than a stock app. Expect users to
  notice it on long queues.
- **It is a workaround, not an API.** Nothing here is an OS-sanctioned
  background execution contract; iOS is merely *choosing* not to suspend a
  process that is legitimately playing audio. Behaviour may change between iOS
  versions, and App Review may ask about the silent audio if the app is
  submitted to the App Store. For a sideloaded/personal build this is the usual
  trade; for a store submission you would need to justify the `audio` mode.
- **Force-quitting defeats it.** Once the user swipes the app away, nothing
  brings the queue back until they reopen the app.
- **The swizzle is global.** Every `applicationState` caller in the process now
  sees `active`, including third-party plugins. That is the point for the upload
  queue, but it can surprise plugins that use the state to throttle their own
  work — hence the battery note above.
- **Rollback.** Keep the original IPA/deb untouched. To undo, revert the six
  files in [What changed](#what-changed) — in particular delete `KeepAlive.m`
  from the target and drop `audio` from `UIBackgroundModes` — and rebuild.
  There is no state to clean up: the component writes only to `tmp/`.
