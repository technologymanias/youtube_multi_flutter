# HEAD — Project Status

> Living status document. Updated at the end of every phase of work.
> Legend: ✅ done · 🔧 in progress · ⏳ pending · ❌ blocked · 🗑 removed

**Last updated:** 2026-11-29 — live queue: a slot now frees its exported
copy the moment it ends, *before* the next job is claimed, and a missing file
tells a revoked Photos permission apart from an iOS storage purge.
`flutter analyze` clean (7 pre-existing issues), **146/146 tests pass**.

---

## Current work

Nothing in flight. Next candidates are listed under [Backlog](#backlog).

| Phase | Feature | State |
|---|---|---|
| 0 | `HEAD.md` status document | ✅ |
| 1 | UUID core: `media_index.dart`, `UploadJob.uuid`, migration | ✅ |
| 2 | Embed UUID tag in YouTube title + Telegram caption | ✅ |
| 3 | `videos.update` (YouTube) + `editMessageCaption` (Telegram) primitives | ✅ |
| 4 | Matching engine `uuid_backfill.dart` | ✅ |
| 5 | Backfill review screen | ✅ |
| 6 | Apply backfill (quota warning + resumable checkpoint) | ✅ |
| 7 | Tests, `flutter analyze`, final HEAD update | ✅ |

---

## The UUID system — how it works

**Format.** Every media item gets a v4 UUID (36 chars, stored locally) plus an
8-character **short tag** drawn from its first 8 hex digits, always containing
at least one letter `a-f` so an all-digit date fragment (`[20261002]`) can
never be mistaken for one. The tag appears in both destinations:

```
YouTube title   02 October 2026 15:30 [a1b2c3d4]
Telegram cap.   #Holiday
                02 October 2026 15:30 [a1b2c3d4]
```

Titles are stored **tag-free** locally; the tag is applied at send time by
`UploadJob.taggedTitle` (`MediaIndex.fitTitle`, capped at YouTube's 100 chars).

**Identity rules.**

| Rule | Where |
|---|---|
| A UUID is minted once per **asset**, not per job | `MediaIndex.resolveOrCreate` |
| Re-queueing an asset **reuses** its existing UUID | same |
| `destination: both` → one job → one UUID for both sides | `UploadScheduler.addJobs` |
| A tag already on a remote item is **authoritative** and adopted, never replaced | `MediaIndex.adoptTag` |
| An existing UUID is never rewritten | `UuidBackfillService._writeLocal` |

**Storage.** Registry lives in `FlutterSecureStorage` under **`media_index_v1`**;
the queue under **`upload_queue`** (`uuid` + `shortTag` per job). Jobs written
by a pre-UUID build are migrated on `UploadScheduler.load()`.

Both blobs are kept **in two stores** — secure storage and a
`SharedPreferences` twin (`*_mirror`) — through `DurableStore`. A read takes
the copy with the newer `savedAt` stamp; a write goes to the mirror first,
then to secure storage with retries. A keychain that refuses to answer
(`errSecInteractionNotAllowed` while locked, entitlement change, plugin fault)
now costs a log line instead of the queue: the mirror serves the read, and
only when *neither* store yields anything does `writesBlocked` engage, which
refuses every save until a read succeeds and shows a retry banner on the queue
page (retried from its 60 s heartbeat and on every resume).

**Matching back-fill** (`lib/services/uuid_backfill.dart`) — 4 tiers:

| Tier | Confidence | Signal |
|---|---|---|
| 1 | `certain` | UUID tag already on the item, or a stored `youtubeVideoId` / `telegramMessageId` |
| 2 | `exact` | Tag-stripped titles byte-identical |
| 3 | `strong` | Original filename matches (`DocumentAttributeFilename` / `titleAsync`) |
| 4 | `probable` | Date within 5 min **and** bytes or duration agree |
| — | `none` | Nothing lined up |

Ambiguous titles (2+ locals in the same minute) are reported as `probable`
with **no** asset chosen — never a coin flip. Date alone is never sufficient.

**Apply order** (`UuidBackfillService.apply`): local index → Telegram (free) →
YouTube (50 quota units each, checkpointed under `uuid_backfill_done` so an
interrupted run resumes without double-charging).


---

## Storage — where the bytes go (and why it hit 2.14 GB)

**Measured on the device, 2026-11-29** (`devicectl device info files` over the
app data container of `com.harlogs.youtubemulti`):

| What | Size |
|---|---|
| Container total | **2.14 GB** |
| `tmp/flutter-images/` — 222 full-size JPEGs | **2.13 GB** (avg 9.6 MB) |
| `Library/` (prefs, WebKit, splash) | 6.8 MB |
| `Documents/` (Telegram downloads) | empty |

`photo_manager` materialises **every** `AssetEntity.file` as a real file in
the app container's `tmp` — `.video`, `.image`, `.audio`, `.other` for the
per-type exports, `flutter-images` for full-size JPEGs — keyed so the same
asset returns the same path, and **nothing in the plugin ever deletes one**.
Two call sites asked for a file per item: queueing (`await v.file` just to
record a name) and uploading (the send itself). An overnight backup of 222
photos therefore left 2.13 GB behind, and iOS — which reclaims `tmp` whenever
it is under pressure — then deleted copies *mid-run*, which is what the queue
rows were reporting as `PathNotFoundException`.

`lib/services/media_cache.dart` owns those folders now:

| Rule | Where |
|---|---|
| Queueing records the file's **name** (`titleAsync`), never a path | `upload_queue_page.dart:581`, `MultiVideoPickerUploadPage.dart` |
| A send **holds** the copy it is reading (`retain`/`release`) | `upload_queue_page.dart` `_runUpload` |
| A slot that **ends** frees its copy immediately (`release(eager: true)`, awaited) — bounded to `concurrentUploads` files on disk, never one per job | `upload_queue_page.dart` `_runUpload` |
| A viewer/player holds the copy it is showing | `local_photo_viewer.dart`, `reel_player_page.dart` |
| A sweep deletes unheld copies older than 10 min — at startup, on the queue heartbeat, and from the drawer's **Cached media** row (the backstop for non-eager readers) | `MediaCache.sweep` |
| A vanished copy is re-exported once and the send retried before anything is marked failed | `upload_queue_page.dart` `_resolveSource` / `_export` |
| A missing file reports **why**: revoked Photos access vs. a copy iOS freed | `upload_queue_page.dart` `_missingFileMessage` |

Android is unaffected: photo_manager returns the gallery's own path there
with no copy, so the sweep finds no folders and does nothing.

---

## Feature status

### Queue & upload core
- ✅ Upload queue with JSON persistence — dual-store (`upload_queue` secure +
  `upload_queue_mirror` prefs, newest-wins by `savedAt`), read retries and a
  `writesBlocked` guard so no save can ever run over an unread blob;
  `lib/services/durable_store.dart`
- ✅ 15/day YouTube quota spread; overflow days become `scheduled`
- ✅ Pause / resume whole queue; rate-limited UI notifications
- ✅ **Live queue** — the Active section is a sliding window of exactly
  `concurrentUploads` rows (`UploadScheduler.activeWindow`): the jobs in
  flight, topped up with the next pending rows the funnel is about to claim.
  Everything else sits under **Waiting** (`waitingJobs`) and moves up one
  place each time a slot frees — a sync may land thousands of rows without any
  of them presenting as running work
- ✅ **Telegram sync ratio** — `Telegram Sync` on the queue page reads
  `done/total` (`UploadScheduler.telegramSyncProgressForAccount`): finished
  out of everything still owed to that phone number, so it advances on every
  completed upload rather than resetting at midnight. YouTube stays a
  calendar number (`n/15`) because the 15-a-day quota is one
- ✅ Retry, remove, clear; per-channel & per-account & per-TG-account counters
- ✅ Single upload funnel `_processNextIfNeeded()` in `upload_queue_page.dart`
- ✅ Background service + app badge count
- ✅ Gallery-copy hygiene — `lib/services/media_cache.dart`: `retain` while a
  send or a viewer is reading, `release(eager: true)` the moment an upload
  slot ends so the queue never holds more than `concurrentUploads` files at
  once, `sweep` of unheld copies older than 10 min at
  startup / on the queue heartbeat / from the drawer's **Cached media** row;
  queueing stores a file *name* (`titleAsync`) instead of exporting a path,
  and a copy that vanished is re-exported and the send retried once before a
  job can fail (the `PathNotFoundException` rows — the ones that also carry
  the 2.14 GB container, see [Storage](#storage--where-the-bytes-go-and-why-it-hit-214-gb))
- ✅ iOS background keep-alive — silent looping tone under the `audio`
  background mode + `applicationState` swizzle so the queue drains while the
  app is backgrounded or the screen is locked — `ios/Runner/KeepAlive.m`
  (full write-up, probes and rollback in `BACKGROUND_KEEPALIVE.md`)

### YouTube
- ✅ Resumable upload (5 MB chunks, 5× retry with backoff) — `youtube_uploader.dart:143`;
  every response is **classified**: 5xx/429/408 + network faults back off
  honouring `Retry-After`, an expired session (404/410) re-initiates and
  restarts the file (max 2 restarts), other 4xx fail immediately so the
  queue page can refresh the token, and the final 200 body is parsed
  leniently (JSON, then a textual id search) so a finished upload is never
  reported as a failure
- ✅ Find-or-create playlist by folder title, then `playlistItems.insert`
- ✅ Channel browser with search, pagination, private-video fallback
- ✅ "Still exists" verification (`youtube_sync.dart` — by videoId, fallback by title)
- ✅ Download video to device; open in YouTube; folder tagging
- ✅ `videos.update` title rewrite (read-modify-write, preserves categoryId /
  description / tags) — `youtube_uploader.dart` `updateVideoTitle`
- ✅ `https://www.googleapis.com/auth/youtube` scope — **requires one
  re-consent on next sign-in**
- ⚠️ Title rewrites cost **50 quota units each**; warned in the review UI

### Telegram
- ✅ MTProto client over raw TCP socket; session/DC persistence
- ✅ Phone + code + 2FA auth
- ✅ Upload video / photo / document to Saved Messages (512 KB parts, resume, thumbnails)
- ✅ Saved Messages browser with type tabs, thumbnail prefetch, multi-select
- ✅ Delete messages; download to device; loopback HTTP stream server for playback
- ✅ Caption-only verification via `messages.search` (now UUID-tag aware)
- ✅ `messages.editMessage` caption rewrite — `TelegramService.editMessageCaption`
- ✅ `DocumentAttributeFilename` parsing → `SavedMessageItem.fileName`
- ✅ Saved-message title probes prefer the unique UUID tag over the date title

### Local media & folders
- ✅ Gallery grid (image/video/audio) with multi-select and trash delete
- ✅ Folders scoped `local` / `youtube` / `telegram`, colour, drag-drop, export/import
- ✅ Folder-strip chips shared across all three grids
- ❌ Local media database — **never existed**; metadata is JSON blobs only

### Phone-data screens (C/L/N/T) — shells ready
- ✅ `lib/services/phone_data_service.dart` — `PhoneDataKind` (contacts/logs/notes/texts),
  `PhoneDataItem`, `PhoneDataService` with a pluggable `reader` hook (empty until connected)
- ✅ `lib/pages/phone_data_list_page.dart` — selectable list screen per category,
  empty-state until a phone-data reader is plugged in
- ✅ `lib/pages/phone_data_bar_buttons.dart` — shared C/L/N/T letter buttons
- ✅ Local picker app bar: C/L/N/T after the V/P/F filters (green accent)
- ✅ Telegram app bar: C/L/N/T after the V/P/F filters (blue accent)
- ⏳ Real readers (contacts / call-log / notes / SMS sources) + upload flow —
  user will specify source files and upload targets next


### Auto sync
- ✅ `MasterSync` 15-minute timer, 4 targets, master + per-target toggles
- ✅ Gallery scan oldest-first, dedupe by `assetId`, unique-title dedupe (`#2`, `#3`)
- ✅ Stats dashboard with week/month/year charts and recent/history lists

### UUID identity system (new)
- ✅ `uuid: ^4.6.0` declared in `pubspec.yaml`
- ✅ `lib/services/media_index.dart` — UUID registry keyed by assetId /
  videoId / messageId / shortTag; `resolveOrCreate` / `link` / `adoptTag`
- ✅ `UploadJob.uuid` + `shortTag` fields and legacy-job migration
- ✅ Tag format `dd MMMM yyyy HH:mm [a1b2c3d4]` on the YouTube title
- ✅ Tag in the Telegram caption (after the `#folder` header lines)
- ✅ UUID reuse when the same asset is queued again (either destination)
- ✅ `lib/services/uuid_backfill.dart` — 4-tier matcher (pure, testable)
- ✅ `lib/services/uuid_backfill_service.dart` — gallery/YouTube/Telegram
  collection + apply with checkpoint
- ✅ `lib/pages/uuid_backfill_page.dart` — review screen, drawer entry
  "UUID back-fill", confidence chips, live quota estimate, progress + report
- ✅ All title matchers now compare tag-stripped forms (YouTube verify,
  browser local badge, `resolveLocalAssetId`, Telegram caption check)

### Quality
- ✅ 9 test files: `upload_scheduler` (52), `media_index` (20),
  `folder_store` (15), `uuid_backfill` (14), `master_sync` (13),
  `media_cache` (16), `durable_store` (9), `telegram_pool` (4),
  `youtube_sync` (3)
- ✅ 146/146 tests pass (`flutter test`)
- ✅ `flutter analyze` — only the 7 issues that predate this work
- ⚠️ `analysis_options.yaml` includes `package:flutter_lints/flutter.yaml`,
  which does not resolve (package not in `dev_dependencies`) — so no lints
  are actually enforced. Add `flutter_lints` to fix.

---

## Architecture map

```
photo_manager (device gallery)
    ├─ manual pick ………… upload_queue_page.dart:511 `_addAssetsToQueue`
    └─ MasterSync 15 min … master_sync.dart:369 `syncNow`
              │
              ▼
   UploadScheduler.addJobs()          ← MediaIndex.resolveOrCreate assigns UUID
   FlutterSecureStorage `upload_queue`
              │
   claimNext() → upload_queue_page.dart `_processNextIfNeeded`
        ├── YouTube  → youtube_uploader.uploadResumable → videoId  ┐ tag in
        └── Telegram → telegram_service.uploadToSavedMessages       ┘ the title
              │
              └─ both ids linked back into MediaIndex

   Drawer → UuidBackfillPage → UuidBackfillService
        collectLocal / collectYoutube / collectTelegram
              → UuidBackfill.match (4 tiers)
              → review + quota warning
              → apply: local → Telegram edit → YouTube videos.update
```

### New files added by the UUID work

| File | Role |
|---|---|
| `lib/services/media_index.dart` | UUID registry + tag helpers |
| `lib/services/durable_store.dart` | Dual-store (secure + prefs mirror) reads/writes |
| `lib/services/uuid_backfill.dart` | Pure matching logic (4 confidence tiers) |
| `lib/services/uuid_backfill_service.dart` | Collection + apply + checkpoint |
| `lib/pages/uuid_backfill_page.dart` | Review / quota / progress UI |
| `test/media_index_test.dart` | 16 tests |
| `test/uuid_backfill_test.dart` | 15 tests |
| `HEAD.md` | This document |

### Storage key reference

| Key | Store | Owner | Contents |
|---|---|---|---|
| `upload_queue` | secure | `upload_scheduler.dart` | `{jobs, deletedTelegram, deletedYoutube, paused}` + `savedAt` |
| `upload_queue_mirror` | prefs | `upload_scheduler.dart` via `durable_store.dart` | newest-wins twin of `upload_queue` |
| `upload_queue_unreadable` | secure | `upload_scheduler.dart` | parked copy of a queue that failed to parse |
| `media_index_v1` | secure | `media_index.dart` | UUID registry |
| `media_index_v1_mirror` | prefs | `media_index.dart` via `durable_store.dart` | newest-wins twin of `media_index_v1` |
| `uuid_backfill_done` | secure | `uuid_backfill_service.dart` | checkpoint of already-rewritten remote ids |
| `media_folders_v1` | prefs | `folder_store.dart:101` | folders + membership |
| `selected_channel_id` | prefs | `account_manager.dart:31` | YouTube channel |
| `master_sync_enabled` / `master_sync_target_*` | prefs | `master_sync.dart:84,88` | sync toggles |
| `telegram_auth_session`, `telegram_session_dc` | secure | `telegram_service.dart:14,20` | MTProto session |
| `telegram_account_key`, `telegram_account_phone` | secure | `telegram_service.dart:26,27` | signed-in TG user |
| `telegram_default_destination` | secure | `telegram_service.dart:21` | youtube/telegram/both |

### Other repos in the parent folder

| Path | Relation |
|---|---|
| `../backend/` | Node YouTube-upload proxy — **unused**; the app uploads directly to Google |
| `../chrome_extension/` | "Auto Job Applier" extension — **unrelated** to this project |

---

## Known constraints / risks

1. **YouTube title rewrite** costs **50 quota units per video** (default
   10 000/day) and needs the `youtube` scope → **one forced re-consent** on
   the next sign-in. The review screen shows the cost before applying and the
   applier aborts the YouTube pass on a 403/429 instead of burning the rest.
2. **YouTube `videos.update` is read-modify-write** — `categoryId`,
   `description`, `tags` are re-sent verbatim so nothing is cleared.
3. **Title cap 100 chars** on YouTube; `MediaIndex.fitTitle` shortens the
   readable part and never the tag.
4. **Same-minute duplicate titles** (the `#2` dedupe hack) are reported as
   ambiguous with no asset chosen — a human decides.
5. **Date alone is never a match.** Tier 4 requires bytes or duration to
   corroborate, otherwise two items from the same five minutes would pair at
   random.
6. **Telegram captions cannot exceed 1024 chars**; `rebuildCaption` keeps the
   leading `#folder` lines and re-fits the body.
7. **No content hashing** exists; `photo_manager` exposes no hash API.
   Matching relies on filename / date / size / duration / UUID tag.
8. `AssetEntity.title` is **empty on iOS** unless `titleAsync` or
   `needTitle: true` is used — the back-fill collector uses `titleAsync`.
9. `flutter_lints` is referenced by `analysis_options.yaml` but not installed,
   so **no lints are enforced**.
10. **The iOS keep-alive is a workaround, not an OS-sanctioned background API.**
    It plays an inaudible looping tone so iOS never suspends the process, which
    keeps the *whole* process awake — background battery drain is noticeably
    higher than stock. The `applicationState` swizzle also lies to every
    caller in the process, third-party plugins included. Force-quitting from
    the app switcher kills the queue outright. See `BACKGROUND_KEEPALIVE.md`
    for on-device settings, verification and rollback.

---

## Backlog — not started

- [ ] `TelegramService._uploadToSavedMessages` still does
      `file.readAsBytes()`, so each Telegram upload holds its **whole file**
      in RAM — with `maxConcurrentUploads` at 5 that is five videos' worth of
      heap, the same jetsam risk the YouTube side was fixed for by reading
      5 MB pieces off disk. Part the payload off disk like YouTube does.
- [ ] Content hashing (MD5/SHA-1 of the file bytes) as a fifth, strongest
      match tier — needs `crypto` added as a direct dependency.
- [ ] Parse YouTube `contentDetails` duration into `YoutubeVideoInfo` so the
      browser page can show it.
- [ ] Install `flutter_lints` so `flutter analyze` actually lints.
- [ ] Surface the UUID tag on queue / Telegram / YouTube tiles so matches are
      visible without opening the back-fill screen.
- [ ] Delete `lib/MultiVideoPickerUploadPage.dart` (dead code, never imported).
- [ ] Delete or wire up `../backend/` (unused Node upload proxy).
- [ ] `../chrome_extension/` is unrelated to this project — consider moving it
      out of the repo.
- [ ] Root git repo has **zero commits** with all three folders untracked.

---

## Changelog

- **2026-11-29** Live queue — *N in flight, free on completion, next one in*.
  The container filling to 2.14 GB had a second, slower face: a copy was
  only reclaimed **10 minutes** after its upload ended, and only when the
  60 s heartbeat, a restart or the drawer button happened to run a sweep. A
  night's backup therefore still grew roughly one copy per finished job
  until iOS did the reclaiming itself — mid-upload, and at that storage
  pressure revoking camera/mic/Photos access app-wide, which is what surfaced
  as `File not found at path`.
  `MediaCache.release` now takes `eager: true`: when the **last** holder
  lets go, a copy this class owns (`isManaged` — never the gallery's own
  file, which is what photo_manager returns on Android) is unlinked at once,
  and the future it returns is **awaited** by `_runUpload`'s `finally`. So
  the order is now exactly the queue's contract: send ends → bytes go back
  to the device → `UploadScheduler._drive` releases the slot → the next job
  is claimed. The 10-minute sweep stays as the backstop for viewers and for
  whatever a process death leaves behind.
  Failures also say which of the two real causes they are:
  `_missingFileMessage()` asks `PhotoManager` first and reports **Photos
  access is off** (Settings → Privacy → Photos) rather than blaming storage,
  and otherwise `UploadScheduler.missingFileError` names low storage
  explicitly so the fix is obvious. That message is now the single source of
  truth, and `_requeuePurgedCopies()` recognises it as well as the legacy
  `PathNotFoundException` — gated by a new persisted `UploadJob.autoRequeued`
  so a job whose gallery file really was deleted gets **one** automatic pass
  instead of bouncing back to `pending` on every launch.
  Tests: `media_cache` eager-release group (5) + the one-pass requeue →
  **146 passing**; `flutter analyze` unchanged at the 7 pre-existing issues.
- **2026-11-29** `PathNotFoundException` failures + the 2.14 GB container —
  one cause, measured on the device with `devicectl device info files`:
  `photo_manager` materialises **every** `AssetEntity.file` into the app's
  `tmp` (`.video`, `.image`, `flutter-images`, …) and nothing ever deletes
  it. The container was 2.14 GB, of which **2.13 GB was 222 full-size JPEGs
  in `tmp/flutter-images`** left by one overnight backup; iOS reclaims `tmp`
  under pressure, so those copies vanished mid-run and the queue rows showed
  `PathNotFoundException: Cannot open file, path = …/tmp/…`.
  New `lib/services/media_cache.dart` — `retain`/`release` around every read,
  `sweep` of unheld copies older than 10 min (single-flight, injectable base
  for tests) at startup, on the queue heartbeat, and from a new **Cached
  media** drawer row that shows the size and clears it on tap. Queueing now
  stores the file's *name* (`titleAsync` → new `UploadJob.fileName`, with
  `sourceFileName` falling back to a legacy `filePath`) instead of exporting
  a path — `upload_queue_page.dart`, `MultiVideoPickerUploadPage.dart`.
  `_runUpload` verifies the path it resolved and, on a `FileSystemException`,
  re-exports the asset and runs the **whole send again** before anything can
  be marked failed; what is left is `_missingFileError`, not an exception
  dump. `UploadScheduler._requeuePurgedCopies()` gives stored
  `PathNotFoundException` jobs one automatic pass on load, so the existing
  failed rows recover without a manual Retry each. Viewers and the reel
  player hold the copy they are showing.
  Tests: `test/media_cache_test.dart` (11), `job file identity` (3) and the
  requeue case → **140 passing**; `flutter analyze` unchanged at the 7
  pre-existing issues.
- **2026-11-27** Data-loss & crash fixes —
  (1) **Queue/statistics lost on restart**: `FlutterSecureStorage` reads can
  fail transiently (locked device, entitlement change) and a failed read used
  to look identical to "empty", so the next save erased the stored queue.
  New `lib/services/durable_store.dart` mirrors every blob into
  `SharedPreferences`, reconciles by `savedAt` (newest wins), retries reads and
  writes, and blocks saves only while neither store is readable;
  `UploadScheduler.retryStorageRead()` + `MediaIndex.retryStorageRead()` re-open
  it from the queue page's heartbeat/resume and an amber banner with a Retry
  button while `writesBlocked`. Saves are also deferred until load completes
  and now coalesce (encode inside the drain loop) instead of chaining every
  encoded copy.
  (2) **Crash when "Telegram photos" sync was turned on**: queuing up to
  3000 assets ran `MediaIndex._save()` per mutation, each eagerly encoding and
  retaining the whole index — multi-GB retained blobs → jetsam kill. Saves are
  coalesced the same way in `media_index.dart`.
  (3) **Upload errors**: `_resumable` now classifies HTTP statuses (retry
  408/429/5xx with `Retry-After`, fail fast on other 4xx, re-initiate an
  expired session on 404/410, lenient parse of the final body) and times out
  stalled requests.
  Tests: `test/durable_store_test.dart` (8) + mirror cases in
  `test/upload_scheduler_test.dart` → **125 passing**; `flutter analyze` still
  at the same 7 pre-existing issues.
- **2026-11-24** iOS background keep-alive — `UIBackgroundModes → audio` in
  `Info.plist`; new `ios/Runner/KeepAlive.m` whose `__attribute__((constructor))`
  swizzles `-[UIApplication applicationState]` to always report `active`
  **before** `main()`, then ~2 s later plays a 4 s / 100 Hz sine at ±1 LSB
  (inaudible, but not digital silence) on a looping `AVAudioPlayer` under
  `AVAudioSessionCategoryPlayback` + `MixWithOthers`; arms a self-rearming
  `UIBackgroundTask` on background entry; re-establishes playback on the
  foreground/background, audio-interruption and media-services-reset
  notifications; and writes `tmp/keepalive_tone.wav` (load marker) plus a 10 s
  `tmp/keepalive_heartbeat.txt` (timestamp / `isPlaying` / real vs reported app
  state). Wired into the Runner target and bridged to `AppDelegate`. No Dart
  changes — the queue already ran unconditionally. Verified on device build and
  in simulator (background heartbeat advanced, swizzle observed); docs in
  `BACKGROUND_KEEPALIVE.md`.
- **2026-10-31** Phone-data shells — C/L/N/T letter buttons added next to the
  V/P/F media filters on both the Local picker and Telegram app bars; shared
  `PhoneDataListPage` + `PhoneDataService` (pluggable reader hook, empty lists
  until the phone-data sources and upload targets are specified).
- **2026-10-02** Phases 0–7 — `HEAD.md`; UUID registry (`media_index.dart`);
  `UploadJob.uuid` + legacy migration; tag embedded in YouTube titles and
  Telegram captions; `videos.update` + `youtube` OAuth scope;
  `editMessageCaption` + `DocumentAttributeFilename` parsing; 4-tier matcher;
  review screen with quota warning and resumable checkpoint; 31 new tests
  (83 total, all passing); `flutter analyze` clean.
- **2026-10-02** Phase 0 — created `HEAD.md`; full project analysis.
