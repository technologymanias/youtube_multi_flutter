# HEAD — Project Status

> Living status document. Updated at the end of every phase of work.
> Legend: ✅ done · 🔧 in progress · ⏳ pending · ❌ blocked · 🗑 removed

**Last updated:** 2026-12-23 — the on-device probe has **run on a real
iPhone** and answered the open question. `flutter analyze` clean (7
pre-existing issues), **191/191 tests pass**, `flutter build ios` ✓,
installed and launched on device.

**Probe verdict (iOS 18.6, iPhone 15 Pro Max): iOS does not allow this app to
post into a shared album.** Seven shared albums all report
`canPerform(.addContent) = false`; a real `PHAssetCollectionChangeRequest`
commit fails with **`[PHPhotosErrorDomain 3300]` = `PHPhotosErrorChangeNotSupported`
("the change request is not supported as configured")** — for a PNG, a HEIC
photo, a video, a newly-created asset in the same change block, the
fetch-result request variant, and both configured destinations ("Iphone" and
"Others"). The identical call into a **regular** album succeeds and is
verified (`control_add` / `control_verify` / `control_remove` all PASS), so the
app, its signing, its permission and the PhotoKit plumbing are all fine — the
**shared album itself** is the boundary. No photo was posted; nothing was
faked.

---

## Current work

**iCloud Shared Albums Sync** — implemented, tested, compiled, installed and
**probed on device**. The software is complete and correct; the operating
system refuses the final step (see [the feature section](#icloud-shared-albums-sync)
and the changelog entry for 2026-12-23). Everything except the shared-album
write itself is verified working — the same code path posts successfully into
a **regular** album.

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
| P1 | Photos Sync — API/SDK investigation (iOS 26.1 headers) | ✅ |
| P2 | Photos Sync — on-device feasibility probe (`SharedAlbumPocPage`) | ✅ run on device |
| P3 | Photos Sync — native channel `SharedAlbumSync.swift` | ✅ compiles |
| P4 | Photos Sync — services (settings, store, scanner, controller, poster) | ✅ |
| P5 | Photos Sync — queue integration (`UploadDestination.sharedAlbum`) | ✅ |
| P6 | Photos Sync — UI (settings page, Sync-page card) | ✅ |
| P7 | Photos Sync — `main.dart` wiring + drawer entry | ✅ |
| P8 | Photos Sync — POC/probe screen + headless probe runner | ✅ run on device |
| P9 | Tests (`photos_sync_test.dart`, 36 cases) | ✅ |
| P10 | `flutter build ios`, `HEAD.md`, commit | ✅ |
| P11 | Exception-safe ObjC bridge + native diagnostic matrix | ✅ run on device |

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

### iCloud Shared Albums Sync (new)

Scans the Photos library, classifies each item by camera model and posts it
into one of two configured **iCloud Shared Albums** — reusing the one existing
queue. There is no second queue, no second retry path, no second database.

**Batch flow** (`PhotosSyncController`):

```
Start → fetch oldest N (default 20) → classify → enqueue → wait for terminal
      states (completed OR failed) → next batch → … → library exhausted
```

| Rule | Where |
|---|---|
| One enqueue API, one status lifecycle, one retry, one persistence blob | `UploadScheduler.addJobs` / `_runUpload` |
| Photos jobs go **straight to `pending`** — no YouTube day scheduling | `upload_scheduler.dart` plain-pending branch |
| Dispatch is a branch at the top of `_runUpload`; **no file export** (PhotoKit posts by asset reference) | `upload_queue_page.dart` `_runSharedAlbumPost` |
| Coverage is **per side** (`youtube` / `telegram` / `sharedAlbum`), so a photos job never blocks the same asset going elsewhere | `upload_scheduler.dart` `_CoverageSide` |
| Duplicate protection keyed on `PHAsset.localIdentifier`, **destination-aware**; the ledger is written only after the poster *verified* the post | `PhotosSyncStore.markUploaded` |
| Changing an album selection never re-uploads — only the explicit **resync** action clears the ledger | `PhotosSyncStore.clearLedger` |
| Classification: model contains `iPhone` (case-insensitive) → iPhone; non-empty model otherwise → Others; **missing model → Unclassified**, never auto-routed | `PhotosLibraryScanner.classifyCameraModel` |
| One `DurableStore` blob `photos_sync_v1` holds ledger + classifications + unclassified shelf + cursor + session/history; settings live in `SharedPreferences` under `photos_sync_` | `photos_sync_store.dart`, `photos_sync_settings.dart` |
| Pause = stop new batches only; Stop = confirm, preserve all work; recovery across restart/background; **no continuous background polling** | controller `pause`/`stop` |
| `countEligible()` returns the **raw library total** (240/5000), never `total − uploaded` | `photos_scanner.dart` |
| Batch id stamped on a row (`photos-$n`) is byte-identical to the id the controller looks jobs up with — a mismatch reads as "batch finished" and would walk the whole library in one go | `ScannedItem.toQueueRow` ↔ `UploadScheduler.sharedAlbumBatch` |

**Settings** — drawer → *Photos Sync Settings*: iPhone/Others album pickers
(with validation), batch size (10/20/30/50/100, default 20, applies to the
*next* batch) and 7 toggles (auto sync, auto-continue, oldest-first, include
photos, include videos, skip previously uploaded, retry failed).

**Sync page card** (in `UploadQueuePage`, mounted only when a controller is
present and never by the sentinel copy): main card (status, albums, batch
size, Start/Pause/Resume/Stop/Retry Failed), Overall Progress
(eligible/uploaded/remaining/failed/skipped/unclassified + bar), Current
Batch, Destination Statistics, Queue Status (reused), Sync History, and the
Unclassified section with per-item iPhone/Others assignment.

**Native side** — `ios/Runner/SharedAlbumSync.swift` on
`com.harlogs.youtubemulti/shared_album_sync`: `listSharedAlbums`,
`checkAlbum`, `postAsset` + `verifyPosted`, `cameraInfo` (two-stage:
offline first, network allowed only on a miss). Registered in
`AppDelegate.swift` through `registrar(forPlugin:)` (the app delegate is a
*registry*, not a registrar). `photo_manager` exposes **no EXIF**, which is
why make/model needs this native reader.

**API feasibility — what the headers say vs. what is proven**

| Claim | Status |
|---|---|
| `fetchAssetCollections(with: .album, subtype: .albumCloudShared)` enumerates shared albums | header-verified |
| `PHCollection.canPerform(.addContent)` is Apple's runtime answer to "may I add?" | header-verified, **not yet run** |
| `PHAssetCollectionChangeRequest(for:)` is nullable and *raises* for a refusing collection | header-verified |
| A third-party app can actually **post** into a shared album | ❗ **unproven** — probe page exists for exactly this |

**Known iOS restrictions / risks**

1. **The whole feature hinges on the probe.** If iOS refuses the change,
   only `PhotoKitSharedAlbumPoster` and the Swift `postAsset` get replaced;
   nothing above that seam changes.
2. iOS 13 deployment target: `PHPhotoLibrary.authorizationStatus(for:)` and
   `.limited` are iOS 14+, so `readWriteGranted()` is availability-gated.
3. No private APIs anywhere; no faked success — `verifyPosted` re-fetches the
   album and only then reports `posted`.
4. Never a full-library enqueue: one fixed-size page window at a time
   (`scanPageSize = 50`, `maxPagesPerBatch = 40`).
5. No hard-coded album ids: both are picked in settings and re-resolved
   (`checkAlbum`) before every run, so a deleted album surfaces as one clear
   "reconfigure" error instead of a stream of failures.
6. Unclassified items are shelved (cap 2000) and never auto-routed; a
   *transient* metadata read failure is left undecided so a later pass can
   retry, only a genuine gap is remembered.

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
- ✅ 10 test files: `upload_scheduler` (52), `media_index` (20),
  `folder_store` (15), `uuid_backfill` (14), `master_sync` (13),
  `media_cache` (16), `durable_store` (9), `telegram_pool` (4),
  `youtube_sync` (3), `photos_sync` (36)
- ✅ 191/191 tests pass (`flutter test`)
- ✅ `flutter analyze` — only the 7 issues that predate this work
- ✅ `flutter build ios --no-codesign` — Runner.app builds (32.2 MB), so
  `SharedAlbumSync.swift` and the `project.pbxproj` entries compile and link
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

### New files added by the iCloud Shared Albums Sync work

| File | Role |
|---|---|
| `lib/services/shared_album_uploader.dart` | `SharedAlbumPoster` seam + `PhotoKitSharedAlbumPoster` + `CameraMetadata` |
| `lib/services/photos_sync_settings.dart` | `SharedPreferences` settings (`photos_sync_`), defaults, validation |
| `lib/services/photos_sync_store.dart` | One blob `photos_sync_v1`: ledger, classifications, shelf, cursor, session, history, skipped |
| `lib/services/photos_scanner.dart` | Incremental oldest-first walk, classification rule, `toQueueRow` |
| `lib/services/photos_sync_controller.dart` | Batch engine (producer) + progress/destination/batch stats |
| `lib/pages/photos_sync_settings_page.dart` | Album pickers, batch size, the 7 toggles |
| `lib/pages/photos_sync_card.dart` | The Sync-page card (all sections incl. Unclassified) |
| `lib/pages/shared_album_poc_page.dart` | On-device probe, steps 1–4 |
| `ios/Runner/SharedAlbumSync.swift` | Method channel: albums, check, post+verify, camera metadata |
| `test/photos_sync_test.dart` | 36 tests: classification, queue round trip, dedup, ledger, batch engine |

**Modified:** `lib/services/upload_scheduler.dart` (enum value appended —
indexes are persisted, so `sharedAlbum` had to be last — plus 7 `photos*`
fields on `UploadJob`, `_CoverageSide`, and the `sharedAlbumJobs` /
`sharedAlbumBatch` / `sharedAlbumBatchUnfinished` getters),
`lib/pages/upload_queue_page.dart` (runner dispatch, `photosSync` param,
card insertion, exhaustive-switch arms), `lib/main.dart` (services, lifecycle,
drawer entry, both `UploadQueuePage` copies), `ios/Runner/AppDelegate.swift`
and `ios/Runner.xcodeproj/project.pbxproj` (4 entries).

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
| `photos_sync_v1` | secure | `photos_sync_store.dart` | photos ledger (asset → album), manual classifications, unclassified shelf, cursor, session snapshot, history, skipped count |
| `photos_sync_v1_mirror` | prefs | `photos_sync_store.dart` via `durable_store.dart` | newest-wins twin of `photos_sync_v1` |
| `photos_sync_*` | prefs | `photos_sync_settings.dart` | batch size, album ids/names, the 7 toggles |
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

- [ ] **Run the Photos Sync probe on a device** (`SharedAlbumPocPage`, steps
      1–4) and report the `postAsset` verdict — the single unknown this whole
      feature rests on. Attach an iPhone (`flutter devices` currently finds
      none; last known device `C3674EA5-8E3C-5963-9589-030514B2C520`).
- [ ] Commit the iCloud Shared Albums Sync work (currently uncommitted).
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

- **2026-12-23** On-device probe — the open question is now **answered**.
  Two build blockers were cleared first: `SharedAlbumSyncBridge.h` declared
  `NSArray<NSDictionary<NSString *, id>>` (a generic argument must be an
  object *pointer*, so `> *>`), and the matrix needed `<UIKit/UIKit.h>` plus
  two corrected selectors — `enumerateObjectsUsingBlock:` and
  `fetchAssetsInAssetCollection:options:` (not `fetchAssetsInCollection:`).
  Driving the phone needed its own work: `devicectl` over wireless drops, and
  **every install left SpringBoard refusing to launch** with
  `FBSOpenApplicationErrorDomain error 3 / Security` even though `codesign`
  verified valid, the signing cert `C9:B3:D8:9D…` *was* one of the two certs
  inside profile `0bfb7e96…`, the team/entitlements matched and the device was
  paired, unlocked and Developer Mode enabled — **`xcrun devicectl device
  reboot` clears it** (twice now). A marker file copied into the container
  (`Documents/shared_album_probe_request.txt`) is the reliable probe trigger;
  env vars and launch arguments both got lost between `devicectl` and the Dart
  isolate, and the report is written **incrementally** so a hang still leaves
  partial output. Results, all on iOS 18.6 with full `authorized` access:
  7 shared albums enumerated, `canPerform(.addContent) = false` on every one
  (along with `canRemove`/`canDelete`/`canRename`); dry run says
  `ok=true code=editable`, proving the change request *creates* fine; then
  every real commit fails with **`[PHPhotosErrorDomain 3300]` =
  `PHPhotosErrorChangeNotSupported`** — the SDK's own `PHError.h` defines
  3300 as "the change request is not supported as configured". The diagnostic
  matrix isolated each remaining variable: `control_add`/`control_verify`/
  `control_remove` **PASS** against a regular album (so the app, signing,
  permission and plumbing work), while `shared_png`, `shared_existing`
  (HEIC), `shared_fetch_result`, `shared_same_block` (asset created in the
  same block), a real post into **"Iphone"**, a real post into the second
  destination **"Others"**, and a **video** post all fail identically with
  3300. **Verdict: iOS does not permit this third-party app to write to a
  shared album — the boundary is the shared album itself, not the asset
  format, the request variant, or the app.** No photo was posted and nothing
  was faked; the probe's earlier "PARTIAL" line was a bug (it credited the
  regular-album control as a shared-album post) and is fixed so only a shared
  album counts as success. The identical code path **does** work against a
  regular album, which is the viable alternative if cross-device photo sync
  is the actual goal. Tests stay **191/191**, `flutter analyze` unchanged at
  the 7 pre-existing issues, `flutter build ios` ✓ and the build is installed
  and running on the phone.
- **2026-12-22** iCloud Shared Albums Sync (Phases 1–10) — a second
  destination for the *same* queue: the Photos library is walked oldest-first
  one 50-item page at a time, each item is classified by camera model
  (`iPhone` → iPhone album, any other non-empty model → Others, no model →
  the Unclassified shelf for a manual decision), and batches of 20 (configurable
  10/20/30/50/100) are handed to `UploadScheduler.addJobs` as ordinary
  `pending` jobs under a new **appended** `UploadDestination.sharedAlbum`
  index — no YouTube day scheduling, no file export, per-side coverage so a
  photos job never blocks Telegram/YouTube for the same asset. The controller
  waits for every job in a batch to reach a terminal state (completed **or**
  failed) before opening the next, never a second queue/retry/scheduler.
  Duplicate protection is keyed on `PHAsset.localIdentifier` and is
  destination-aware; the ledger in `photos_sync_v1` is written **only** after
  the poster re-fetched the album and found the asset — never on an unverified
  success — and only an explicit resync clears it (changing albums alone never
  re-uploads). New `SharedAlbumSync.swift` on
  `com.harlogs.youtubemulti/shared_album_sync` supplies `listSharedAlbums`,
  `checkAlbum`, `postAsset` + `verifyPosted` and a two-stage `cameraInfo`
  (ImageIO for stills, `AVAsset` for video; offline first, network only on a
  miss) because `photo_manager` has no EXIF API. UI: a **Photos Sync
  Settings** drawer screen (album pickers with validation, batch size, 7
  toggles) and a card on the Status page with Overall Progress
  (eligible/uploaded/remaining/failed/skipped/unclassified), Current Batch,
  Destination Statistics, Queue Status, Sync History and per-item iPhone/Others
  assignment for unclassified media. Pause stops new batches only; Stop is a
  confirm-and-preserve; the cursor, session and ledger survive a restart and
  are re-walked from the top on a later Start (the ledger short-circuits every
  decided item, so a re-walk costs page fetches, not metadata reads).
  Three logic defects were found by the new tests and fixed while building:
  `countEligible()` now returns the raw library total (it subtracted the
  ledger, which made Overall Progress climb twice as fast as reality), the
  queue listener now settles a finished batch and notifies **regardless of
  run state** (jobs queued before a Stop keep running and must still reach
  the ledger) while only *advancing* when running, and `skipped` is now a
  real persisted count (queue refusals + Skip presses) instead of a hard-coded
  0. A fourth, subtler one: the row stamped `photosBatchId: '1'` while the
  controller looked up `'photos-1'`, which is indistinguishable from "batch
  finished" and would have walked the entire library in a single window — the
  stamp now matches the id byte for byte. Native build fixed through
  `FlutterPlugin` conformance, `registrar(forPlugin:)` (the app delegate is a
  registry, not a registrar), iOS 14 availability gating for a 13.0 target,
  `canPerform(_:)`, `PHContentEditingInputRequestOptions`, a proper
  `CGImageSourceCreateWithURL` → `CopyPropertiesAtIndex` pair and the
  `AVMetadataIdentifier.*` renames. Tests: `test/photos_sync_test.dart` (36)
  → **191 passing**; `flutter analyze` unchanged at the 7 pre-existing
  issues; `flutter build ios --no-codesign` ✓.
  **Still unproven on device:** whether iOS lets a third-party app post into a
  shared album at all — `SharedAlbumPocPage` exists to answer that, and no
  iPhone is currently attached.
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
