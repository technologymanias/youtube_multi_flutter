import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'background_service.dart';
import 'durable_store.dart';
import 'media_index.dart';
import 'upload_cancel.dart';

enum JobStatus { pending, uploading, completed, failed, scheduled }

/// Where a job's copy is going.
///
/// `sharedAlbum` was **appended**: both this enum and [JobStatus] persist as
/// their `index`, so inserting a value in the middle would silently re-point
/// every job already on disk. Existing predicates stay correct for the new
/// value — `uploadedToYoutube` and `uploadedToTelegram` are both false for it,
/// which is what keeps the YouTube day quota, `MasterSync` and the Stats page
/// filters untouched by photos work.
enum UploadDestination { youtube, telegram, both, sharedAlbum }

class UploadJob {
  final String id;
  final String assetId;
  String title;
  final String? filePath;

  /// The gallery file's name, with no directory.
  ///
  /// Recorded on its own because resolving a *path* means asking
  /// `photo_manager` to materialise a full-size copy of the file in the
  /// app's `tmp` — one copy per queued item, which is how a single overnight
  /// backup took the container to 2 GB. The name alone (`titleAsync`) keeps
  /// the identity work that needs it (UUID matching by original filename)
  /// without writing a byte; the path is resolved at upload time.
  final String? fileName;

  /// Cross-platform identity for this media item. Assigned when the job is
  /// created and reused for every destination, so the same file lands in the
  /// YouTube title and the Telegram caption carrying the *same* UUID.
  /// Nullable only for jobs written by a build that predates the UUID work —
  /// [UploadScheduler.load] back-fills them on startup.
  String? uuid;

  /// The 8-character display form of [uuid] (`[a1b2c3d4]`). Stored so the
  /// queue UI never has to re-derive it, and so a title already carrying the
  /// tag stays byte-identical across restarts.
  String? shortTag;

  JobStatus status;
  double progress;
  DateTime? scheduledDate;
  DateTime? completedAt;
  String? youtubeVideoId;
  String? telegramMessageId;
  String? error;
  String? statusMessage;

  /// Whether this job has already taken its one automatic pass after its
  /// file was found missing (the iOS storage purge). Persisted, because the
  /// requeue runs on every load: without the flag a job whose gallery copy
  /// really was deleted would bounce back to `pending` forever, once per
  /// launch, instead of staying put for the user's Retry.
  bool autoRequeued;

  String channelId;
  String accountEmail;
  UploadDestination destination;
  String? folder;

  /// The Telegram account the copy was sent to, recorded when the upload
  /// finished — "Telegram today" is that account's number, so signing into
  /// a different phone number shows that number's uploads instead.
  String telegramAccountId;

  // --- iCloud Shared Albums Sync payload (photos jobs only) ---------------
  // Every field appended and null-defaulted, exactly like `autoRequeued` and
  // `telegramAccountId` were, so an older blob still loads: `fromJson` asks
  // for each one with `?? ''` and gets the empty string back.

  /// The destination shared album's `PHAssetCollection.localIdentifier`.
  /// Never hardcoded, never assumed stable — re-resolved before every batch
  /// so a deleted album becomes one clear error instead of failing jobs.
  String? photosAlbumId;

  /// The album's title at queue time, for display without a PhotoKit round
  /// trip on every row.
  String? photosAlbumName;

  /// The camera model the classification was drawn from. Recorded so the UI
  /// can show *why* an item went where it went.
  String? photosCameraModel;

  /// Which batch of the session submitted this job. Lets the Current Batch
  /// card count its own rows out of the shared queue without a second queue.
  String? photosBatchId;

  /// The operation this job performs. One value today
  /// (`shared_album_upload`); carried because the specification asks the
  /// payload to name it, and a future `unpost`/`resync` would need it.
  String? photosOperation;

  /// `true` for a video, `false` for a still, `null` for anything queued by a
  /// build that predates this field. Needed because the classification rules
  /// and the include-videos switch both act on media type, and the queue row
  /// must be able to say what it is without a PhotoKit round trip.
  bool? photosIsVideo;

  /// The asset's creation date, ISO-8601. Carried on the job so the failed
  /// list can show *when the photo was taken* — the queue has no other place
  /// to learn it, and asking `photo_manager` per rendered row would mean a
  /// platform call inside a build.
  String? photosCreatedAt;

  UploadJob({
    required this.id,
    required this.assetId,
    required this.title,
    this.filePath,
    this.fileName,
    this.uuid,
    this.shortTag,
    this.status = JobStatus.pending,
    this.progress = 0,
    this.scheduledDate,
    this.completedAt,
    this.youtubeVideoId,
    this.telegramMessageId,
    this.error,
    this.statusMessage,
    this.autoRequeued = false,
    this.channelId = '',
    this.accountEmail = '',
    this.destination = UploadDestination.youtube,
    this.folder,
    this.telegramAccountId = '',
    this.photosAlbumId,
    this.photosAlbumName,
    this.photosCameraModel,
    this.photosBatchId,
    this.photosOperation,
    this.photosIsVideo,
    this.photosCreatedAt,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'assetId': assetId,
    'title': title,
    'filePath': filePath,
    'fileName': fileName,
    'uuid': uuid,
    'shortTag': shortTag,
    'status': status.index,
    'progress': progress,
    'scheduledDate': scheduledDate?.toIso8601String(),
    'completedAt': completedAt?.toIso8601String(),
    'youtubeVideoId': youtubeVideoId,
    'telegramMessageId': telegramMessageId,
    'error': error,
    'statusMessage': statusMessage,
    'autoRequeued': autoRequeued,
    'channelId': channelId,
    'accountEmail': accountEmail,
    'destination': destination.index,
    'folder': folder,
    'telegramAccountId': telegramAccountId,
    'photosAlbumId': photosAlbumId,
    'photosAlbumName': photosAlbumName,
    'photosCameraModel': photosCameraModel,
    'photosBatchId': photosBatchId,
    'photosOperation': photosOperation,
    'photosIsVideo': photosIsVideo,
    'photosCreatedAt': photosCreatedAt,
  };

  factory UploadJob.fromJson(Map<String, dynamic> json) => UploadJob(
    id: json['id'] as String,
    assetId: json['assetId'] as String,
    title: json['title'] as String,
    filePath: json['filePath'] as String?,
    fileName: json['fileName'] as String?,
    uuid: json['uuid'] as String?,
    shortTag: json['shortTag'] as String?,
    status: JobStatus.values[json['status'] as int],
    progress: (json['progress'] as num).toDouble(),
    scheduledDate: json['scheduledDate'] != null ? DateTime.parse(json['scheduledDate'] as String) : null,
    completedAt: json['completedAt'] != null ? DateTime.parse(json['completedAt'] as String) : null,
    youtubeVideoId: json['youtubeVideoId'] as String?,
    telegramMessageId: json['telegramMessageId'] as String?,
    error: json['error'] as String?,
    statusMessage: json['statusMessage'] as String?,
    autoRequeued: json['autoRequeued'] as bool? ?? false,
    channelId: json['channelId'] as String? ?? '',
    accountEmail: json['accountEmail'] as String? ?? '',
    destination: json['destination'] != null
        ? UploadDestination.values[json['destination'] as int]
        : UploadDestination.youtube,
    folder: json['folder'] as String?,
    telegramAccountId: json['telegramAccountId'] as String? ?? '',
    photosAlbumId: json['photosAlbumId'] as String?,
    photosAlbumName: json['photosAlbumName'] as String?,
    photosCameraModel: json['photosCameraModel'] as String?,
    photosBatchId: json['photosBatchId'] as String?,
    photosOperation: json['photosOperation'] as String?,
    photosIsVideo: json['photosIsVideo'] as bool?,
    photosCreatedAt: json['photosCreatedAt'] as String?,
  );

  String get displayName =>
      title.isNotEmpty ? title : (filePath != null ? filePath!.split('/').last : assetId);

  /// The file's name on the device, from [fileName] when the job carries
  /// one, else from the directory of a legacy [filePath]. What the identity
  /// work matches on, and never a path — asking for a path is what used to
  /// fill the container with copies.
  String? get sourceFileName =>
      fileName ?? (filePath != null ? filePath!.split('/').last : null);

  /// The title as it must be sent to a destination: base title plus the short
  /// UUID tag (`02 October 2026 15:30 [a1b2c3d4]`). Identical for YouTube and
  /// Telegram — that byte-identity is what lets one be matched to the other —
  /// and capped at 100 characters because that is YouTube's title limit.
  String get taggedTitle => MediaIndex.fitTitle(title, shortTag);

  bool get uploadedToYoutube => destination == UploadDestination.youtube || destination == UploadDestination.both;
  bool get uploadedToTelegram => destination == UploadDestination.telegram || destination == UploadDestination.both;

  /// Whether this job posts into an iCloud Shared Album. Its own predicate
  /// rather than a fold of the two above: a photos job belongs to neither of
  /// those sides and must never be counted against the YouTube quota or the
  /// Telegram backlog.
  bool get isSharedAlbumJob => destination == UploadDestination.sharedAlbum;
}

/// One destination side's coverage answer, built in a single pass over the
/// queue by [UploadScheduler._sideCoverage] and tested per asset by
/// [UploadScheduler._isSpokenFor].
///
///  * `claimed` — assets a job on this side still owes (or whose copy is
///    still believed to be up): already spoken for, never queued again.
///  * `hasJob` — assets with *any* job on this side. Only an asset outside
///    this set falls through to the media index, which is what lets a
///    cleared queue remember that a file went up.
typedef _SideCoverage = ({Set<String> claimed, Set<String> hasJob});

/// The independent coverage sides a job can sit on.
///
/// Deliberately **not** `UploadDestination`: `both` spans two sides, and the
/// media index only has a verdict for the YouTube and Telegram ones. The
/// shared-album side is answered from the queue alone — the photos ledger in
/// `PhotosSyncStore` is what carries its history across a cleared queue, and
/// mixing it into the media index would give YouTube or Telegram credit for a
/// photo neither of them received.
enum _CoverageSide { youtube, telegram, sharedAlbum }

class UploadScheduler extends ChangeNotifier {
  static const int youtubeDailyLimit = 15;

  /// How many days of YouTube work a sync is allowed to keep queued ahead.
  ///
  /// Five days — not "everything on the phone". A device with ten years of
  /// clips would otherwise land roughly 10000 scheduled rows the moment the
  /// toggle went on, each of them years away from its date, which is a queue
  /// nobody can read and a plan nobody can cancel sensibly. Five days is what
  /// a person can see coming, and the horizon moves on its own: as each day
  /// is spent, completed jobs stop counting (see [queuedYoutubeCount]) and
  /// the next sync tops the queue back up to the cap.
  static const int youtubeSyncDays = 5;

  /// The whole YouTube sync queue, in not-yet-uploaded jobs: 5 days × 15/day.
  ///
  /// [MasterSync] slices every sync's scan to the room this leaves, so
  /// flipping a category off and on again tops the queue *up to* the cap
  /// instead of adding a second cap's worth on top of it.
  static int get youtubeSyncQueueCap => youtubeDailyLimit * youtubeSyncDays;

  /// YouTube jobs that still owe the destination an upload: pending,
  /// uploading, scheduled onto a later day, or failed and waiting for its
  /// retry. Completed jobs are finished work and hold no room — that is what
  /// lets the cap refill itself a day at a time instead of locking the queue
  /// shut once it has been filled once.
  int queuedYoutubeCount() => _jobs
      .where((j) => j.uploadedToYoutube && j.status != JobStatus.completed)
      .length;

  /// How many uploads may be in flight at once.
  ///
  /// Both destinations send in fixed-size pieces straight off disk now
  /// (YouTube puts 5 MB chunks on the wire, Telegram parts its payload the
  /// same way), so a slot costs a chunk rather than a whole video — which is
  /// what used to force this down to 4. 5 is the ceiling the drawer offers.
  static const int maxConcurrentUploads = 5;

  /// How many uploads run in parallel out of the box.
  ///
  /// The queue used to default to strictly serial (1), which is what made a
  /// freshly restored queue look like it was "waiting for the current
  /// upload" forever. 4 is the default now; the drawer can still pick
  /// anything in 1..[maxConcurrentUploads].
  static const int defaultConcurrentUploads = 4;

  /// What a job is marked with when its file is not on the device any more.
  ///
  /// The wording matters: the two real causes are a file deleted from the
  /// gallery, and iOS purging the exported copy because the phone is short
  /// on storage — which is also what makes iOS revoke camera/mic permission
  /// app-wide. Saying "freed by iOS" alone had people reading it as a
  /// deleted video; saying the storage half out loud is what points at the
  /// fix (free some space, then Retry).
  static const String missingFileError =
      'File not found on this device — it was deleted from the gallery, or '
      'iOS freed the copy because the iPhone is low on storage. Free some '
      'space, then tap Retry.';

  static const String _storageKey = 'upload_queue';

  /// Parked copy of a queue blob that could not be parsed, written before
  /// anything is allowed to write over it.
  static const String _unreadableKey = 'upload_queue_unreadable';

  static const _storage = FlutterSecureStorage();

  /// Every save goes to the keychain *and* to a SharedPreferences mirror
  /// (`upload_queue_mirror`), and every load takes whichever copy is newer.
  /// The statistics on the home page are computed from these same jobs, so
  /// this one blob is what "queue empty / stats zero after a restart" always
  /// comes down to: a keychain read that failed, or a keychain write that
  /// never landed. The mirror is the insurance against both.
  final DurableStore _store = DurableStore();

  /// In-flight [load], so a save that arrives before the stored queue has
  /// been read waits for it instead of writing the empty in-memory queue
  /// over the real one.
  Future<void>? _loading;

  /// Set once the stored queue has been read into memory (or storage proved
  /// unreadable). Only then may [_save] run without waiting for [_loading].
  bool _loaded = false;

  /// Set only when a *read* of the queue threw.
  ///
  /// A failed read looks exactly like "no queue yet", and the natural next
  /// step — saving the (empty) queue back — is what turns a transient
  /// keychain failure into permanent loss of the queue, the statistics and
  /// every YT/TG badge at once. While this is set, [load] has failed and
  /// every save is refused.
  bool _writesBlocked = false;

  /// Whether storage has been read successfully during this session.
  /// False only after a failed read; a fresh install (key absent) is fine.
  bool get writesBlocked => _writesBlocked;

  List<UploadJob> _jobs = [];
  DateTime _lastUiNotify = DateTime.fromMillisecondsSinceEpoch(0);

  /// When the whole queue is paused, [pump] hands out nothing *and* every
  /// upload already in flight is asked to stop at its next piece boundary.
  /// A pause button that only stops new jobs from starting while five
  /// uploads keep visibly crawling is not a pause — so the running ones
  /// unwind too, each going back to `pending` for resume to restart
  /// (Telegram keeps the parts it already sent, YouTube opens a fresh
  /// session).
  bool _paused = false;

  bool get paused => _paused;

  /// Jobs whose runner has been asked to abandon the file mid-send.
  ///
  /// The runner polls [isCancelRequested] between pieces and unwinds by
  /// throwing [UploadCancelled]. The entry lives until the runner ends (or
  /// the pause is lifted before the runner ever noticed, which turns a
  /// quick pause/resume into a no-op), so the engine can tell "stopped on
  /// purpose" from "died without a verdict" when the runner returns.
  final Set<String> _cancelRequested = {};

  /// Whether the runner of [jobId] should stop sending at the next piece.
  bool isCancelRequested(String jobId) => _cancelRequested.contains(jobId);

  Future<void> setPaused(bool value) async {
    if (_paused == value) return;
    _paused = value;
    if (value) {
      // Ask the running uploads to stop. pump() is gated on _paused as
      // well, so nothing new starts either — this set is the other half.
      for (final id in _inFlight) {
        _cancelRequested.add(id);
      }
    } else {
      // A pause the runners never got around to noticing becomes a no-op:
      // clearing the requests lets them finish the file they are on.
      _cancelRequested.clear();
    }
    await _save();
    notifyListeners();
    if (!value) pump();
    debugPrint('[Queue] ${value ? "paused" : "resumed"}');
  }

  /// How many jobs [pump] will hand out before the funnel stops asking.
  /// [defaultConcurrentUploads] (4) unless the user picked something else.
  int _concurrentUploads = defaultConcurrentUploads;

  int get concurrentUploads => _concurrentUploads;

  static int _clampConcurrency(int value) => value < 1
      ? 1
      : (value > maxConcurrentUploads ? maxConcurrentUploads : value);

  Future<void> setConcurrentUploads(int value) async {
    final clamped = _clampConcurrency(value);
    if (clamped == _concurrentUploads) return;
    _concurrentUploads = clamped;
    // Deliberate and load-bearing, and deliberately *before* the await: the
    // queue fills its newly-freed slots on this notification instead of
    // waiting for an in-flight upload to finish first — or for a keychain
    // write that may well fail to come back.
    notifyListeners();
    pump();
    await _save();
    debugPrint('[Queue] concurrency set to $_concurrentUploads');
  }

  // ---------------------------------------------------------------- engine
  //
  // The funnel lives here rather than in the queue page: a page can be
  // rebuilt, kept alive, or never opened at all, and none of that may stop
  // uploads or (worse) let two copies of the page each claim work.

  /// The upload the engine hands claimed jobs to. Supplied by the queue
  /// page — the only place that can reach gallery files, the YouTube token
  /// and the Telegram socket — so *policy* (how many, which one, in what
  /// order) stays here and *mechanism* stays there.
  Future<void> Function(UploadJob job)? _runner;

  /// Jobs this engine has handed to [_runner] and not yet seen finish.
  ///
  /// Anything marked `uploading` from outside this set is a leftover from a
  /// run that died mid-upload; [_reclaimStale] puts those back to `pending`.
  /// Left alone they would sit on today's YouTube budget forever, which is
  /// exactly how a queue ends up refusing its own 15-a-day and starting
  /// Telegram instead.
  final Set<String> _inFlight = {};

  /// Occupied slots: [_inFlight], plus the instants between a claim and its
  /// insertion into that set.
  int _activeUploads = 0;

  /// Re-entrancy guard. [claimNext] notifies listeners synchronously, and a
  /// listener is allowed to call [pump] straight back — without this the
  /// inner pump would reclaim a job the outer one had just claimed but had
  /// not yet registered as in flight.
  bool _pumping = false;

  /// Slots currently taken. Exposed for tests and for the queue header.
  int get activeUploads => _activeUploads;

  /// Ids of the jobs currently with the runner.
  Set<String> get inFlightJobs => Set.unmodifiable(_inFlight);

  /// Registers the engine's runner and immediately fills every free slot.
  ///
  /// The kick is deferred by one microtask because this is called from a
  /// page's `initState`: a claim notifies listeners synchronously, and a
  /// notification that turns into `setState` while the frame that is
  /// building that page is still on the stack is exactly the re-entry
  /// Flutter warns about.
  void attachRunner(Future<void> Function(UploadJob job) runner) {
    _runner = runner;
    scheduleMicrotask(pump);
  }

  /// Stops claiming new work for [runner]. An upload already in flight keeps
  /// running to completion — aborting mid-file would only throw away the
  /// bytes already sent — and its slot is still released when it ends.
  void detachRunner(Future<void> Function(UploadJob job) runner) {
    if (!identical(_runner, runner)) return;
    _runner = null;
  }

  @override
  void dispose() {
    // Nothing may claim work once the scheduler is gone; the slots held by
    // uploads still in flight are about to be meaningless anyway.
    _runner = null;
    super.dispose();
  }

  /// Claims up to [concurrentUploads] jobs and starts each one.
  ///
  /// Safe to call from anywhere, as often as you like: [_pumping] collapses
  /// re-entrant calls into the loop that is already running, and the loop
  /// re-reads [_concurrentUploads] on every pass, so raising the setting
  /// mid-upload tops the new slots up on this very call.
  void pump() {
    if (_pumping) return;
    final runner = _runner;
    if (runner == null || _paused) return;
    _pumping = true;
    try {
      _reclaimStale();
      while (_activeUploads < _concurrentUploads) {
        final job = claimNext();
        if (job == null) return; // queue empty, paused, or quota-blocked
        _activeUploads++;
        _inFlight.add(job.id);
        unawaited(_drive(runner, job));
        // Telegram used to stop the funnel here: every file went over one
        // socket, so a second job would only queue behind the first while
        // holding a slot YouTube could be using. Each upload now opens a
        // connection of its own from `TelegramService`'s pool, so a Telegram
        // job claims a slot exactly like a YouTube one and the loop keeps
        // going until the setting's worth of work is in flight.
      }
    } finally {
      _pumping = false;
    }
  }

  Future<void> _drive(
    Future<void> Function(UploadJob job) runner,
    UploadJob job,
  ) async {
    var cancelled = false;
    try {
      await runner(job);
    } on UploadCancelled {
      // The queue asked this job to stop (a pause). Not a failure — the
      // job goes back in line below.
      cancelled = true;
    } catch (e) {
      debugPrint('[Queue] runner threw for ${job.id}: $e');
      if (job.status == JobStatus.uploading) {
        await markFailed(job.id, '$e');
      }
    } finally {
      _inFlight.remove(job.id);
      // True if this runner was asked to stop — either it told us by
      // throwing, or it swallowed the signal and returned while still
      // `uploading` (both count; only the engine knows either way).
      cancelled = _cancelRequested.remove(job.id) || cancelled;
      if (job.status == JobStatus.uploading) {
        if (cancelled) {
          // Stopped mid-file on purpose: back to `pending`, so resume
          // restarts it rather than the row sitting there as a failure the
          // user never asked for.
          job.status = JobStatus.pending;
          job.progress = 0;
          job.statusMessage = null;
          await _save();
          notifyListeners();
        } else {
          // A runner that returns without giving the job a verdict would
          // otherwise be reclaimed by the next pump and started again,
          // forever. Every real runner marks the job itself; this only
          // catches the ones that do not.
          await markFailed(job.id, 'Upload ended without a result');
        }
      }
      if (_activeUploads > 0) _activeUploads--;
      pump();
    }
  }

  /// Puts every `uploading` job the engine does not own back to `pending`.
  void _reclaimStale() {
    var changed = false;
    for (final job in _jobs) {
      if (job.status != JobStatus.uploading) continue;
      if (_inFlight.contains(job.id)) continue;
      job.status = JobStatus.pending;
      job.progress = 0;
      job.statusMessage = null;
      changed = true;
      debugPrint('[Queue] reclaimed stale upload ${job.id}');
    }
    if (changed) unawaited(_save());
  }

  /// Progress/status updates fire for every upload chunk; notifying the UI on
  /// each one saturates the main isolate, so these are rate-limited.
  void _notifyThrottled({int minIntervalMs = 300}) {
    final now = DateTime.now();
    if (now.difference(_lastUiNotify).inMilliseconds < minIntervalMs) return;
    _lastUiNotify = now;
    notifyListeners();
  }

  /// Drops the sorted-list memos before every broadcast.
  ///
  /// Every queue mutation ends in a notification (the throttled progress
  /// path included), so this is the exact moment [_completedJobsCache] and
  /// [_recentJobsCache] stop being fresh: invalidating any later would let
  /// a rebuild read a stale order, and invalidating earlier costs nothing.
  @override
  void notifyListeners() {
    _completedJobsCache = null;
    _recentJobsCache = null;
    super.notifyListeners();
  }

  /// Job ids whose Telegram copy was confirmed deleted inside Telegram.
  ///
  /// Persisted alongside the jobs: a restart must not hand every upload its
  /// badge back just because the answer lived only in memory.
  final Set<String> _deletedTelegramJobIds = {};

  /// Same story as [_deletedTelegramJobIds], for copies deleted on YouTube.
  final Set<String> _deletedYoutubeJobIds = {};

  /// Whether the job's Telegram copy is still believed to exist. The TG badge
  /// is only shown while this is true.
  bool isOnTelegram(UploadJob job) =>
      job.uploadedToTelegram && !_deletedTelegramJobIds.contains(job.id);

  /// Whether the job's YouTube copy is still believed to exist. Mirrors
  /// [isOnTelegram] so the YT badge reflects what is really on the channel
  /// instead of what was true when the upload finished.
  bool isOnYoutube(UploadJob job) =>
      job.uploadedToYoutube && !_deletedYoutubeJobIds.contains(job.id);

  /// Applies one round of verification against Telegram. [present] re-enables
  /// the badge, [absent] clears it, and anything in neither list keeps
  /// whatever it already had — an unverifiable probe must never silently
  /// restore a badge the user already saw disappear.
  void applyTelegramVerdict(
      {required Set<String> present, required Set<String> absent}) {
    if (_applyVerdict(_deletedTelegramJobIds, present: present, absent: absent)) {
      _persistVerdicts();
      notifyListeners();
    }
  }

  /// One round of verification against YouTube, with the same contract as
  /// [applyTelegramVerdict].
  void applyYoutubeVerdict(
      {required Set<String> present, required Set<String> absent}) {
    if (_applyVerdict(_deletedYoutubeJobIds, present: present, absent: absent)) {
      _persistVerdicts();
      notifyListeners();
    }
  }

  bool _applyVerdict(Set<String> store,
      {required Set<String> present, required Set<String> absent}) {
    var changed = false;
    for (final id in present) {
      if (store.remove(id)) changed = true;
    }
    for (final id in absent) {
      if (store.add(id)) changed = true;
    }
    return changed;
  }

  void clearDeletedOnTelegram(String jobId) {
    if (_deletedTelegramJobIds.remove(jobId)) {
      _persistVerdicts();
      notifyListeners();
    }
  }

  void clearDeletedOnYoutube(String jobId) {
    if (_deletedYoutubeJobIds.remove(jobId)) {
      _persistVerdicts();
      notifyListeners();
    }
  }

  /// The verdicts ride in the same secure-storage blob as the jobs, so they
  /// are written through [_save] rather than a key of their own.
  void _persistVerdicts() {
    unawaited(_save());
  }

  List<UploadJob> get jobs => List.unmodifiable(_jobs);
  int get totalCount => _jobs.length;
  int get pendingCount => _jobs.where((j) => j.status == JobStatus.pending).length;
  int get scheduledCount => _jobs.where((j) => j.status == JobStatus.scheduled).length;
  int get uploadingCount => _jobs.where((j) => j.status == JobStatus.uploading).length;
  int get completedCount => _jobs.where((j) => j.status == JobStatus.completed).length;
  int get failedCount => _jobs.where((j) => j.status == JobStatus.failed).length;

  /// Whether [job] counts for [channelId]'s numbers. Jobs queued before the
  /// app recorded a channel carry no id and stay visible for every channel —
  /// they are this device's own history, not another channel's.
  static bool belongsToChannel(UploadJob job, String? channelId) =>
      channelId == null ||
      channelId.isEmpty ||
      job.channelId.isEmpty ||
      job.channelId == channelId;

  /// Whether [job] counts for the Google account [accountEmail]: the same
  /// "no id recorded, so it belongs to whoever is signed in" rule as
  /// [belongsToChannel], for accounts instead of channels.
  static bool belongsToAccount(UploadJob job, String? accountEmail) =>
      accountEmail == null ||
      accountEmail.isEmpty ||
      job.accountEmail.isEmpty ||
      job.accountEmail == accountEmail;

  /// Whether [job] counts for the Telegram account [accountId]. Same rule
  /// again: uploads finished before the app recorded which phone number
  /// they went to belong to every account until they are attributed.
  static bool belongsToTelegramAccount(UploadJob job, String? accountId) =>
      accountId == null ||
      accountId.isEmpty ||
      job.telegramAccountId.isEmpty ||
      job.telegramAccountId == accountId;

  bool _completedOn(UploadJob j, String today) =>
      j.status == JobStatus.completed &&
      j.completedAt != null &&
      j.completedAt!.toIso8601String().substring(0, 10) == today;

  /// Today's YouTube uploads for one channel — the number the 15-a-day ring
  /// is out of. A `both` job counts here (it did use a YouTube slot), which
  /// is the same arithmetic [_youtubeDateCounts] spends the quota with.
  int todayYoutubeCountForChannel(String? channelId) {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    return _jobs
        .where((j) =>
            _completedOn(j, today) &&
            j.uploadedToYoutube &&
            belongsToChannel(j, channelId))
        .length;
  }

  /// Today's Telegram uploads for one account, so signing into a different
  /// phone number shows that number's uploads. Null means "no account
  /// known" and falls back to the whole device's count.
  int todayTelegramCountForAccount(String? accountId) {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    return _jobs
        .where((j) =>
            _completedOn(j, today) &&
            j.uploadedToTelegram &&
            belongsToTelegramAccount(j, accountId))
        .length;
  }

  /// The live-queue ratio for Telegram: `(done, total)` for one account,
  /// rendered as `222/2937`.
  ///
  /// [todayTelegramCountForAccount] answers a calendar question; this one
  /// answers a backlog question. The denominator is everything the queue
  /// still owes Telegram — pending, uploading and scheduled — plus what it
  /// has already delivered, so the pair reads as progress *through* the
  /// backlog rather than through the day, and it moves the moment an upload
  /// finishes. Failed jobs are left out of both: nobody owes Telegram a file
  /// until someone retries it.
  ///
  /// Unattributed jobs (`telegramAccountId` empty) count for every account
  /// until they are attributed, the same rule [belongsToTelegramAccount]
  /// applies everywhere else.
  (int done, int total) telegramSyncProgressForAccount(String? accountId) {
    var done = 0;
    var total = 0;
    for (final j in _jobs) {
      if (!j.uploadedToTelegram) continue;
      if (!belongsToTelegramAccount(j, accountId)) continue;
      if (j.status == JobStatus.failed) continue;
      total++;
      if (j.status == JobStatus.completed) done++;
    }
    return (done, total);
  }

  /// Completed uploads belonging to one Google account.
  int completedCountForAccount(String? accountEmail) => _jobs
      .where((j) =>
          j.status == JobStatus.completed &&
          belongsToAccount(j, accountEmail))
      .length;

  /// Failed jobs belonging to one Google account.
  int failedCountForAccount(String? accountEmail) => _jobs
      .where((j) =>
          j.status == JobStatus.failed && belongsToAccount(j, accountEmail))
      .length;

  /// Work still waiting (pending, uploading or scheduled) for one account.
  int queuedCountForAccount(String? accountEmail) => _jobs
      .where((j) =>
          (j.status == JobStatus.pending ||
              j.status == JobStatus.uploading ||
              j.status == JobStatus.scheduled) &&
          belongsToAccount(j, accountEmail))
      .length;

  /// Credits Telegram uploads finished before the app recorded which
  /// account they went to. They were sent by whatever account is signed in
  /// now — this device has only ever held one session at a time — so they
  /// join that account's numbers instead of floating across every future
  /// login. Jobs that already know their account are never re-stamped.
  void attributeLegacyTelegramJobs(String accountId) {
    if (accountId.isEmpty) return;
    var changed = false;
    for (final j in _jobs) {
      if (j.uploadedToTelegram && j.telegramAccountId.isEmpty) {
        j.telegramAccountId = accountId;
        changed = true;
      }
    }
    if (!changed) return;
    unawaited(_save());
    notifyListeners();
  }

  List<UploadJob> get pendingAndActive =>
      _jobs.where((j) => j.status == JobStatus.pending || j.status == JobStatus.uploading).toList();

  /// The **live window**: at most [concurrentUploads] rows.
  ///
  /// Everything the engine has in flight, topped up with the next pending
  /// rows it is about to claim. This is what the queue page's "Active"
  /// section renders, and it is the whole point of the live queue: a sync
  /// may land 3000 rows in [pendingAndActive], but only `concurrentUploads`
  /// of them are ever shown as running — the rest sit behind them in
  /// [waitingJobs] until a slot frees, at which point the window slides on
  /// and the finished job's copy is already gone from disk.
  ///
  /// In-flight rows come first rather than in queue order: they are the
  /// ones genuinely occupying a slot, and a concurrency setting lowered
  /// mid-run must not push a running job out of view.
  List<UploadJob> get activeWindow {
    final inFlight =
        _jobs.where((j) => j.status == JobStatus.uploading).toList();
    final pending = _jobs.where((j) => j.status == JobStatus.pending).toList();
    final room = _concurrentUploads - inFlight.length;
    return <UploadJob>[...inFlight, ...pending.take(room > 0 ? room : 0)];
  }

  /// The backlog behind [activeWindow]: every pending job the window did
  /// not take. Nothing is dropped — it is simply waiting its turn.
  List<UploadJob> get waitingJobs {
    final taken = <String>{for (final j in activeWindow) j.id};
    return _jobs
        .where((j) => j.status == JobStatus.pending && !taken.contains(j.id))
        .toList();
  }

  List<UploadJob> get scheduledJobs =>
      _jobs.where((j) => j.status == JobStatus.scheduled).toList();

  /// Memoized sort of the completed history.
  ///
  /// The shell rebuilds every page on each notification — several times a
  /// second while uploads run — and both Home and the queue page used to
  /// re-filter and re-sort the whole history on each of those rebuilds.
  /// Every queue mutation ends in [notifyListeners], which clears this
  /// cache, so the list is exactly as fresh as a recomputed one.
  ///
  /// Read-only: callers must copy before sorting or splicing.
  List<UploadJob>? _completedJobsCache;

  List<UploadJob> get completedJobs =>
      _completedJobsCache ??= (_jobs
          .where((j) => j.status == JobStatus.completed)
          .toList()
        ..sort((a, b) =>
            (b.completedAt ?? DateTime(0)).compareTo(a.completedAt ?? DateTime(0))));

  List<UploadJob> get failedJobs =>
      _jobs.where((j) => j.status == JobStatus.failed).toList();

  /// Every iCloud Shared Album job in the queue, in queue order — the
  /// queue's own view of this feature. The Sync page's Photos card counts
  /// from this, so there is exactly one source of truth for "what is queued"
  /// and no second queue to keep in step.
  List<UploadJob> get sharedAlbumJobs =>
      _jobs.where((j) => j.isSharedAlbumJob).toList();

  /// One batch's jobs, for the Current Batch card. A batch is identified by
  /// the id stamped when it was submitted, which is what lets the card count
  /// its own rows out of a queue that also holds Telegram and YouTube work.
  List<UploadJob> sharedAlbumBatch(String batchId) => _jobs
      .where((j) => j.isSharedAlbumJob && j.photosBatchId == batchId)
      .toList();

  /// Whether [batchId] still owes anything: `pending` or `uploading` means
  /// the batch is not done. `failed` and `completed` are both **terminal** —
  /// a batch must finish with its failures recorded and move on, never wait
  /// forever for a job that is not going to succeed by itself.
  bool sharedAlbumBatchUnfinished(String batchId) => _jobs.any(
    (j) =>
        j.isSharedAlbumJob &&
        j.photosBatchId == batchId &&
        (j.status == JobStatus.pending ||
            j.status == JobStatus.uploading ||
            j.status == JobStatus.scheduled),
  );

  Future<void> init() async {
    await load();
  }

  /// Reads the stored queue.
  ///
  /// Concurrent callers share one read (see [_loading]), and a read that
  /// fails locks every save instead of letting the empty in-memory queue run
  /// over the real one — [retryStorageRead] is how that gets undone, and the
  /// mirror in [DurableStore] is what keeps the queue *visible* while the
  /// keychain is the thing that is broken.
  Future<void> load() =>
      _loading ??= _load().whenComplete(() => _loading = null);

  /// Re-reads storage after a failed read, so a transient keychain failure
  /// (device still locked, app launched in the background) is not stuck for
  /// the whole session. Called from the queue page's heartbeat and from the
  /// banner it shows while [writesBlocked] is set.
  Future<void> retryStorageRead() {
    if (!_writesBlocked) return Future<void>.value();
    _loading = null;
    _loaded = false;
    debugPrint('[Queue] retrying storage read');
    return load();
  }

  Future<void> _load() async {
    try {
      final read = await _store.read(key: _storageKey);
      if (read.unreadable) {
        // Neither store produced a copy, so the queue we are about to show
        // is *not* proof that nothing is stored. Lock every save until a read
        // succeeds — an empty queue written over the real one cannot be
        // undone — and say so on screen rather than showing a silent zero.
        _writesBlocked = true;
        debugPrint('[Queue] storage unreadable — the queue is shown empty and '
            'every save is refused until a read succeeds: '
            '${read.secureError}');
        notifyListeners();
        return;
      }
      _writesBlocked = false;
      final data = read.value;
      if (data == null || data.isEmpty) {
        debugPrint('[Queue] storage read: nothing stored (fresh install)');
        return;
      }
      try {
        final decoded = jsonDecode(data);
        if (decoded is List) {
          // Legacy shape: the raw job list, before the TG verdict was stored.
          _jobs = decoded
              .map((e) => UploadJob.fromJson(e as Map<String, dynamic>))
              .toList();
        } else if (decoded is Map<String, dynamic>) {
          _jobs = [
            for (final e in (decoded['jobs'] as List?) ?? const [])
              UploadJob.fromJson(e as Map<String, dynamic>),
          ];
          _paused = decoded['paused'] as bool? ?? false;
          final stored = (decoded['concurrentUploads'] as num?)?.toInt();
          // Every save written before this default existed carried the old
          // serial value (1) whether or not the user ever chose it, so a stored
          // 1 with no version marker is a legacy default, not a deliberate
          // pick — bump it once. Once the marker is on, a stored 1 is the
          // user's own choice and is left alone.
          final legacySerial =
              decoded['concurrencyVersion'] == null && stored == 1;
          _concurrentUploads = _clampConcurrency(legacySerial
              ? defaultConcurrentUploads
              : (stored ?? defaultConcurrentUploads));
          _deletedTelegramJobIds
            ..clear()
            ..addAll(
                ((decoded['deletedTelegram'] as List?) ?? const [])
                    .map((e) => '$e'));
          _deletedYoutubeJobIds
            ..clear()
            ..addAll(
                ((decoded['deletedYoutube'] as List?) ?? const [])
                    .map((e) => '$e'));
        } else {
          // Not a shape we have ever written: treat it as unreadable rather
          // than as an empty queue, or the first save would erase it.
          throw FormatException('unexpected queue shape ${decoded.runtimeType}');
        }
        // Ids for jobs that no longer exist would otherwise linger forever.
        final known = {for (final j in _jobs) j.id};
        _deletedTelegramJobIds.removeWhere((id) => !known.contains(id));
        _deletedYoutubeJobIds.removeWhere((id) => !known.contains(id));
      } catch (e) {
        // The only copy of the queue is this blob. Park it under its own key
        // before any later save is allowed to write over it.
        debugPrint('[Queue] stored queue could not be parsed ($e) — raw copy '
            'kept under $_unreadableKey');
        await _stashUnreadable(data);
        // Nothing usable came out of it: stop here so no save runs over the
        // copy just stashed. A partial parse (jobs landed, a later field did
        // not) keeps what it got instead of throwing it away.
        if (_jobs.isEmpty) return;
      }
      // From here the in-memory queue *is* the real one, so a save that
      // arrives while the migration steps below are still running no longer
      // has to wait for this load (waiting on it would deadlock — the save
      // is about to be issued by this very load).
      _loaded = true;
      debugPrint('[Queue] storage read: ${_jobs.length} job(s) '
          '(${data.length} bytes)');
      try {
        await _backfillUuids();
        _rescheduleAfterRestart();
        _requeuePurgedCopies();
      } catch (e) {
        // A migration/scheduling failure must not stop the queue from loading
        // — the jobs are already in memory and are what the UI shows.
        debugPrint('[Queue] post-load step failed: $e');
      }
      notifyListeners();
      pump();
    } finally {
      // Every exit — fresh install, unreadable storage, corrupt blob — ends
      // the "wait for load" window. From here [_writesBlocked] is what
      // protects the stored data.
      _loaded = true;
    }
  }

  /// Best-effort copy of a blob we could not parse, kept so it can still be
  /// recovered by hand instead of being overwritten by the next save.
  Future<void> _stashUnreadable(String raw) async {
    try {
      await _storage.write(key: _unreadableKey, value: raw);
    } catch (e) {
      debugPrint('[Queue] could not stash the unreadable queue: $e');
    }
  }

  /// Puts back in line the jobs that died because their file was not on the
  /// device any more — the raw `PathNotFoundException` older builds stored,
  /// and [UploadJob.missingFileError] the readable message newer ones do.
  ///
  /// Both mean the same thing: the *copy* photo_manager had exported into
  /// the app's `tmp` is gone (reclaimed by iOS under storage pressure), or
  /// the gallery item itself was deleted. In the first case the asset is
  /// still there, so a fresh export makes the job runnable again and the
  /// queue should recover by itself instead of waiting for a manual Retry
  /// on every row.
  ///
  /// **One pass only**, recorded in [UploadJob.autoRequeued]: a job whose
  /// gallery file really was deleted would otherwise match this predicate
  /// on every single launch and bounce back to `pending` forever.
  void _requeuePurgedCopies() {
    var changed = false;
    for (final job in _jobs) {
      if (job.status != JobStatus.failed) continue;
      if (job.autoRequeued) continue;
      final error = job.error ?? '';
      if (!error.contains('PathNotFoundException') &&
          error != UploadScheduler.missingFileError) {
        continue;
      }
      job.autoRequeued = true;
      job.status = JobStatus.pending;
      job.progress = 0;
      job.error = null;
      job.statusMessage = null;
      changed = true;
    }
    if (!changed) return;
    debugPrint('[Queue] re-queued jobs whose exported copy had been freed '
        'by iOS — the gallery asset is still there (one automatic pass each)');
    unawaited(_save());
    notifyListeners();
    pump();
  }

  /// Gives every job a UUID.
  ///
  /// Three cases, in order:
  ///  1. The job already carries a `uuid` from a previous run — nothing to do.
  ///  2. The title already ends in a `[a1b2c3d4]` tag (a run that crashed
  ///     after uploading but before persisting the id) — adopt that tag's
  ///     UUID if it is in the index, otherwise parse it as the short tag.
  ///  3. Legacy job with no UUID at all — ask the index, which **reuses the
  ///     asset's existing entry** so a file uploaded to YouTube last week and
  ///     queued for Telegram this week end up sharing one id.
  Future<void> _backfillUuids() async {
    final index = MediaIndex.instance;
    await index.ensureLoaded();
    var changed = 0;

    for (final job in _jobs) {
      if (job.uuid != null && job.uuid!.isNotEmpty) {
        if (job.shortTag == null || job.shortTag!.isEmpty) {
          job.shortTag = index.byUuid(job.uuid!)?.shortTag;
        }
        continue;
      }

      final tagged = MediaIndex.parseTag(job.title);
      MediaIdentity? identity;
      if (tagged != null) {
        identity = index.byShortTag(tagged);
        job.shortTag = tagged;
      }
      identity ??= await index.resolveOrCreate(
        assetId: job.assetId,
        title: MediaIndex.stripTag(job.title),
        fileName: job.sourceFileName,
        fileSize: null,
      );
      job.uuid = identity.uuid;
      job.shortTag = identity.shortTag;
      // Keep the stored title canonical (tag-free); the tag is applied at
      // send time by [UploadJob.taggedTitle].
      final clean = MediaIndex.stripTag(job.title);
      if (clean != job.title) {
        job.title = clean;
      }
      changed++;
    }

    if (changed > 0) {
      await index.flush();
      await _save();
      debugPrint('[Queue] back-filled UUID on $changed job(s)');
    }
  }

  /// Set when the in-memory queue changed and the stored copy may be stale.
  /// Saves coalesce through this instead of queueing one encoded copy of the
  /// whole queue per change — see [_drainSaves].
  bool _savePending = false;

  /// The single in-flight drain of [_savePending].
  Future<void>? _saveDrain;

  Future<void> _save() {
    if (_writesBlocked) {
      // load() could not read storage, so the queue in memory is not the
      // stored one — writing it back would erase whatever is really there.
      debugPrint('[Queue] save refused: the stored queue has not been read '
          'successfully yet');
      return Future<void>.value();
    }
    if (!_loaded) {
      // The stored queue has not been read yet. Writing now would publish
      // the empty in-memory queue, so wait for the read first.
      final pending = _loading;
      if (pending != null) return pending.then((_) => _save());
    }
    _savePending = true;
    return _saveDrain ??= _drainSaves();
  }

  /// Writes the queue until nothing is pending any more.
  ///
  /// The blob is encoded *inside* the loop, right before it is written, so a
  /// backlog of changes costs one encoded copy rather than one per change —
  /// and a change that lands while a write is in flight is picked up by the
  /// next pass, so nothing is dropped. Encoding up front (the old shape)
  /// kept one full copy of the queue alive per queued write, which is
  /// exactly how a photo sync of a few thousand assets could grow into
  /// hundreds of megabytes and get the app killed mid-run.
  Future<void> _drainSaves() async {
    try {
      while (_savePending) {
        _savePending = false;
        if (_writesBlocked) break;
        final data = jsonEncode(<String, dynamic>{
          'jobs': _jobs.map((j) => j.toJson()).toList(),
          'deletedTelegram': _deletedTelegramJobIds.toList(),
          'deletedYoutube': _deletedYoutubeJobIds.toList(),
          'paused': _paused,
          'concurrentUploads': _concurrentUploads,
          // Marks the value above as post-migration: from now on a stored 1
          // means the user asked for serial, and load() must honour it.
          'concurrencyVersion': 1,
          // Lets the next load pick this copy over an older one still sitting
          // in the other store — see DurableStore.stampOf.
          'savedAt': DateTime.now().toUtc().toIso8601String(),
        });
        try {
          await _store.write(key: _storageKey, value: data);
        } catch (e) {
          // A keychain write must never take a caller down with it — the
          // queue is already updated in memory, and the mirror/next pass
          // carries it anyway.
          debugPrint('[Queue] save failed: $e');
        }
        // Deliberately not awaited: the badge is cosmetic, and it must never
        // be able to hold up the drain that carries the queue itself.
        unawaited(updateBadgeCount(pendingCount + uploadingCount));
      }
    } finally {
      _saveDrain = null;
    }
  }

  void _rescheduleAfterRestart() {
    for (final job in _jobs) {
      if (job.status == JobStatus.uploading) {
        job.status = JobStatus.pending;
        job.progress = 0;
      }
    }
    // Whose day has arrived is decided by the same quota-aware promotion the
    // live tick uses, so reopening the app after a week away cannot pull four
    // days of YouTube uploads into one morning.
    promoteDueScheduled();
  }

  /// How many of [channelId]'s YouTube slots are already spoken for on each
  /// date: completed uploads sit on the date they finished, scheduled work on
  /// the date it is waiting for, and undated pending work against today.
  ///
  /// This is the same arithmetic [addJobs] uses to decide whether a new video
  /// still fits on a day, so promotion and scheduling can never disagree
  /// about how full today is.
  Map<String, int> _youtubeDateCounts(String channelId, String todayKey) {
    final counts = <String, int>{};
    for (final j in _jobs) {
      if (j.channelId != channelId || !j.uploadedToYoutube) continue;
      String dateKey;
      if (j.status == JobStatus.completed && j.completedAt != null) {
        dateKey = j.completedAt!.toIso8601String().substring(0, 10);
      } else if (j.status == JobStatus.scheduled && j.scheduledDate != null) {
        dateKey = j.scheduledDate!.toIso8601String().substring(0, 10);
      } else if (j.status == JobStatus.pending ||
          j.status == JobStatus.uploading) {
        dateKey = todayKey;
      } else {
        continue;
      }
      counts[dateKey] = (counts[dateKey] ?? 0) + 1;
    }
    return counts;
  }

  /// Turns scheduled jobs whose day has arrived into runnable ones, and
  /// returns whether anything changed.
  ///
  /// [_rescheduleAfterRestart] only runs while the app is loading, so a queue
  /// left open across midnight would otherwise sit on its schedule forever.
  /// YouTube jobs are only promoted while that day still has slots: a queue
  /// that was closed for a week must not dump four days of uploads into one
  /// morning — the plan keeps rolling 15 onto the next day instead. Telegram
  /// has no daily cap, so those promote as soon as they are due.
  bool promoteDueScheduled() {
    final now = DateTime.now();
    final todayKey = now.toIso8601String().substring(0, 10);
    final slotsLeft = <String, int>{};
    var changed = false;

    final due = _jobs
        .where((j) =>
            j.status == JobStatus.scheduled &&
            j.scheduledDate != null &&
            !j.scheduledDate!.isAfter(now))
        .toList()
      ..sort((a, b) =>
          a.scheduledDate!.compareTo(b.scheduledDate!));

    for (final job in due) {
      if (job.uploadedToYoutube) {
        final left = slotsLeft.putIfAbsent(
          job.channelId,
          () => youtubeDailyLimit -
              (_youtubeDateCounts(job.channelId, todayKey)[todayKey] ?? 0),
        );
        if (left <= 0) continue;
        slotsLeft[job.channelId] = left - 1;
      }
      job.status = JobStatus.pending;
      job.scheduledDate = null;
      changed = true;
    }

    if (changed) {
      unawaited(_save());
      notifyListeners();
      pump();
    }
    return changed;
  }

  /// [folder] tags every created job with the local folder it came from: it
  /// drives the Telegram `#folder` caption, the YouTube playlist the upload
  /// lands in, and the queue row's own label. Nullable so gallery picks —
  /// which are not filed anywhere — stay untagged.
  ///
  /// Returns the asset ids that actually received a job. **Every** path that
  /// grows the queue — gallery picks, category sync, master sync, a
  /// double-tap racing itself — funnels through here, so "is this file
  /// already spoken for?" is answered *here* rather than in each caller: a
  /// caller that forgets to ask, or a scan whose coverage went stale while
  /// the gallery was being walked, cannot produce the duplicate pile-up
  /// that used to build up.
  Future<List<String>> addJobs(List<Map<String, String>> videos, String channelId, String accountEmail, {UploadDestination destination = UploadDestination.youtube, String? folder}) async {
    final today = DateTime.now();
    final index = MediaIndex.instance;
    await index.ensureLoaded();

    // Filter before anything else: a refused video must not consume a
    // YouTube day slot or get a UUID stamped on it.
    //
    // The verdict is computed **once per destination side** rather than asked
    // job-by-job for every asset: a category sync hands over the whole
    // remainder of the gallery in a single call, and re-walking the queue (and
    // the media index) for each of those assets made the check quadratic in
    // queue size — minutes of frozen UI on a big phone. Same rule, same
    // order, one pass each.
    final coverage = <_CoverageSide, _SideCoverage>{
      for (final side in _sidesOf(destination)) side: _sideCoverage(side),
    };
    final accepted = <Map<String, String>>[];
    final seen = <String>{};
    var skipped = 0;
    for (final video in videos) {
      final assetId = video['assetId']!;
      if (!seen.add(assetId)) {
        skipped++; // the same file listed twice in one batch
        continue;
      }
      if (_isSpokenFor(coverage, index, assetId)) {
        skipped++;
        continue;
      }
      accepted.add(video);
    }
    if (skipped > 0) {
      debugPrint('[Queue] addJobs: skipped $skipped already-queued or '
          'already-uploaded, accepting ${accepted.length}');
    }
    if (accepted.isEmpty) return const [];

    if (destination == UploadDestination.youtube ||
        destination == UploadDestination.both) {
      final todayStr = today.toIso8601String().substring(0, 10);

      // Count YouTube jobs already assigned to each date for this channel.
      // Shared with promoteDueScheduled() so adding and rolling the queue
      // forward always read the same "how full is this day" answer.
      final dateCounts = _youtubeDateCounts(channelId, todayStr);

      int dayOffset = 0;
      for (final video in accepted) {
        while (true) {
          final dateKey = today.add(Duration(days: dayOffset)).toIso8601String().substring(0, 10);
          final count = dateCounts[dateKey] ?? 0;
          if (count < youtubeDailyLimit) {
            dateCounts[dateKey] = count + 1;
            break;
          }
          dayOffset++;
        }

        final job = UploadJob(
          id: '${video['assetId']}_${DateTime.now().millisecondsSinceEpoch}_${_jobs.length}',
          assetId: video['assetId']!,
          title: video['title']!,
          filePath: video['filePath'],
          channelId: channelId,
          accountEmail: accountEmail,
          destination: destination,
          folder: folder,
        );
        await _assignUuid(job, index, video);

        if (dayOffset > 0) {
          job.status = JobStatus.scheduled;
          job.scheduledDate = today.add(Duration(days: dayOffset));
        }

        _jobs.add(job);
      }
    } else {
      // Telegram and Shared Albums alike: neither has a daily quota, so
      // there is no day-slot arithmetic to do — straight to `pending`, where
      // `pump()` picks them up like any other work. The photos payload is
      // copied across so the runner knows which album to post into without
      // consulting the settings again (a mid-run album change must not
      // re-route a job that is already queued).
      for (final video in accepted) {
        final job = UploadJob(
          id: '${video['assetId']}_${DateTime.now().millisecondsSinceEpoch}_${_jobs.length}',
          assetId: video['assetId']!,
          title: video['title']!,
          filePath: video['filePath'],
          channelId: channelId,
          accountEmail: accountEmail,
          destination: destination,
          folder: folder,
          photosAlbumId: video['photosAlbumId'],
          photosAlbumName: video['photosAlbumName'],
          photosCameraModel: video['photosCameraModel'],
          photosBatchId: video['photosBatchId'],
          photosOperation: video['photosOperation'],
          photosIsVideo: video.containsKey('photosIsVideo')
              ? video['photosIsVideo'] == 'true'
              : null,
          photosCreatedAt: video['photosCreatedAt'],
        );
        await _assignUuid(job, index, video);
        _jobs.add(job);
      }
    }
    await _save();
    notifyListeners();
    pump();
    return [for (final v in accepted) v['assetId']!];
  }

  /// Whether [assetId] is already spoken for on the sides [coverage] holds
  /// — the answer that keeps the same file from being queued twice.
  ///
  /// Two sources, in order, per destination side:
  ///
  ///  1. **The queue itself** ([_SideCoverage.claimed]). Any job counts while
  ///     it is pending, scheduled, uploading or failed — a failed one is
  ///     sitting there for its retry button, and queueing it again would
  ///     only put a duplicate next to it. A *completed* job counts while
  ///     its copy is still believed to be on the destination; once
  ///     verification has confirmed that copy was deleted, the file is
  ///     fair game again.
  ///  2. **The media index**, but only when the queue holds no job for
  ///     this side at all ([_SideCoverage.hasJob]): completed jobs leave
  ///     with "clear all", yet the index keeps the video id / message id,
  ///     so a later sync still knows the file went out. While a job exists,
  ///     that job's own verdict from (1) is the finer-grained answer and
  ///     wins.
  ///
  /// The lookup itself is two set hits; everything expensive was done when
  /// [coverage] was built.
  bool _isSpokenFor(
    Map<_CoverageSide, _SideCoverage> coverage,
    MediaIndex index,
    String assetId,
  ) {
    for (final entry in coverage.entries) {
      final side = entry.value;
      if (side.claimed.contains(assetId)) return true;
      if (side.hasJob.contains(assetId)) continue;
      // The media index has no shared-album verdict — its identities carry a
      // YouTube id and Telegram message ids and nothing else. The photos
      // side's "already up" answer comes from `PhotosSyncStore`, which the
      // scanner consults before it ever builds a row.
      if (entry.key == _CoverageSide.sharedAlbum) continue;
      final identity = index.byAssetId(assetId);
      final uploaded = identity != null &&
          (entry.key == _CoverageSide.youtube
              ? (identity.youtubeVideoId?.isNotEmpty ?? false)
              : identity.telegramMessageIds.isNotEmpty);
      if (uploaded) return true;
    }
    return false;
  }

  /// One pass over the queue for one destination side: which assets are
  /// claimed by a job there, and which have any job there at all.
  ///
  /// [UploadScheduler.addJobs] builds this once per side before filtering a
  /// batch, so the per-asset answer costs set lookups instead of a walk —
  /// the two sets are exactly the two clauses [_isSpokenFor] tests.
  _SideCoverage _sideCoverage(_CoverageSide side) {
    final claimed = <String>{};
    final hasJob = <String>{};
    for (final j in _jobs) {
      if (!_jobOnSide(j, side)) continue;
      hasJob.add(j.assetId);
      if (j.status != JobStatus.completed) {
        claimed.add(j.assetId);
        continue;
      }
      final stillThere = switch (side) {
        _CoverageSide.youtube => isOnYoutube(j),
        _CoverageSide.telegram => isOnTelegram(j),
        // A finished photos job means the poster *verified* the asset is in
        // the album, so there is nothing to re-check — and nothing that could
        // put it back in the pool by accident.
        _CoverageSide.sharedAlbum => true,
      };
      if (stillThere) claimed.add(j.assetId);
    }
    return (claimed: claimed, hasJob: hasJob);
  }

  /// Which side of the coverage map [job] belongs to.
  static bool _jobOnSide(UploadJob j, _CoverageSide side) => switch (side) {
    _CoverageSide.youtube => j.uploadedToYoutube,
    _CoverageSide.telegram => j.uploadedToTelegram,
    _CoverageSide.sharedAlbum => j.isSharedAlbumJob,
  };

  /// The destination sides [destination] puts a file on. `both` reaches
  /// neither caller today (routing splits it into two passes) but is
  /// answered conservatively: covered on either side means covered.
  static Iterable<_CoverageSide> _sidesOf(UploadDestination destination) =>
      switch (destination) {
        UploadDestination.youtube => const [_CoverageSide.youtube],
        UploadDestination.telegram => const [_CoverageSide.telegram],
        UploadDestination.both => const [
          _CoverageSide.youtube,
          _CoverageSide.telegram,
        ],
        UploadDestination.sharedAlbum => const [_CoverageSide.sharedAlbum],
      };

  /// Stamps [job] with the UUID for its asset.
  ///
  /// The index is asked first, so re-queueing a file that was already sent
  /// (to either destination) re-uses the id it already wears — YouTube and
  /// Telegram then carry the same tag without any further coordination.
  ///
  /// Same first rule as the UUID scan: a title that already ends in an
  /// `[a1b2c3d4]` tag is authoritative, so that tag is adopted rather than a
  /// fresh id being minted next to it. Only an untagged title falls through
  /// to the asset lookup.
  Future<void> _assignUuid(
    UploadJob job,
    MediaIndex index,
    Map<String, String> video,
  ) async {
    final incoming = video['title'] ?? job.title;
    final tagged = MediaIndex.parseTag(incoming);
    MediaIdentity? identity;
    if (tagged != null) {
      identity = index.byShortTag(tagged);
      job.shortTag = tagged;
    }
    identity ??= await index.resolveOrCreate(
      assetId: job.assetId,
      title: MediaIndex.stripTag(incoming),
      fileName: video['fileName'] ?? video['filePath']?.split('/').last,
    );
    job.uuid = identity.uuid;
    job.shortTag = identity.shortTag;
    job.title = MediaIndex.stripTag(job.title);
  }

  /// The next job to run.
  ///
  /// Two gates, in order:
  ///
  ///  1. **Due** — `pending` and not pushed to a later day.
  ///  2. **Priority** — a YouTube job goes first *while its channel still has
  ///     a slot left today*. Telegram is only ever reached once **no**
  ///     waiting YouTube job is claimable: the day's 15 are spent (finished
  ///     plus in flight), or there is simply no YouTube work left. A day
  ///     with no YouTube waiting falls straight through to Telegram.
  ///
  /// The budget is re-read on every claim, so it resets itself at midnight —
  /// "15 a day" needs no scheduled job to promote for it to hold, and a
  /// YouTube job blocked today is simply claimed tomorrow.
  UploadJob? claimNext() {
    // A paused queue claims nothing — this is the single gate every upload
    // path goes through, so pausing here stops the whole queue at once.
    if (_paused) return null;

    final now = DateTime.now();
    final due = _jobs
        .where((j) =>
            j.status == JobStatus.pending &&
            (j.scheduledDate == null ||
                j.scheduledDate!.isBefore(now) ||
                j.scheduledDate!.day == now.day))
        .toList();
    if (due.isEmpty) return null;

    // Pass 1 — YouTube, unconditionally ahead of anything Telegram found.
    // Its own pass rather than a running `chosen` variable so there is no
    // ordering trick to get wrong: a Telegram job can only be reached after
    // every waiting YouTube job has been tested against the budget.
    for (final j in due) {
      if (j.uploadedToYoutube && _youtubeHasSlotToday(j)) {
        return _begin(j);
      }
    }

    // Pass 2 — Telegram, and only now: every waiting YouTube job is either
    // over budget for today or not a YouTube job at all.
    for (final j in due) {
      if (!j.uploadedToYoutube) return _begin(j);
    }
    return null;
  }

  UploadJob _begin(UploadJob job) {
    job.status = JobStatus.uploading;
    job.progress = 0;
    notifyListeners();
    return job;
  }

  /// Whether [job] still fits inside its channel's 15-a-day YouTube budget:
  /// what has finished today plus whatever is uploading right now (counting
  /// only the finished ones would overshoot the cap the moment uploads run
  /// concurrently). Pending work is deliberately *not* counted — that is what
  /// the budget is for — and scheduled work has been pushed to another day.
  bool _youtubeHasSlotToday(UploadJob job) =>
      _youtubeSlotsUsedToday(job.channelId) < youtubeDailyLimit;

  int _youtubeSlotsUsedToday(String channelId) {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    var used = 0;
    for (final j in _jobs) {
      if (!j.uploadedToYoutube) continue;
      // Same attribution rule as belongsToChannel: a job recorded without a
      // channel counts against every budget, and an empty lookup key counts
      // everything — the conservative answer for a legacy job.
      if (channelId.isNotEmpty &&
          j.channelId.isNotEmpty &&
          j.channelId != channelId) {
        continue;
      }
      if (j.status == JobStatus.uploading) {
        used++;
      } else if (j.status == JobStatus.completed &&
          j.completedAt != null &&
          j.completedAt!.toIso8601String().substring(0, 10) == today) {
        used++;
      }
    }
    return used;
  }

  Future<void> markProgress(String id, double progress) async {
    final idx = _jobs.indexWhere((j) => j.id == id);
    if (idx == -1) return;
    _jobs[idx].progress = progress;
    _notifyThrottled();
  }

  Future<void> setStatusMessage(String id, String message) async {
    final idx = _jobs.indexWhere((j) => j.id == id);
    if (idx == -1) return;
    if (_jobs[idx].statusMessage == message) return;
    _jobs[idx].statusMessage = message;
    _notifyThrottled();
  }

  Future<void> markCompleted(String id, {String youtubeVideoId = '', String telegramMessageId = '', String? telegramAccountId}) async {
    final idx = _jobs.indexWhere((j) => j.id == id);
    if (idx == -1) return;
    _jobs[idx].status = JobStatus.completed;
    _jobs[idx].progress = 1.0;
    if (youtubeVideoId.isNotEmpty) _jobs[idx].youtubeVideoId = youtubeVideoId;
    if (telegramMessageId.isNotEmpty) _jobs[idx].telegramMessageId = telegramMessageId;
    if (telegramAccountId != null && telegramAccountId.isNotEmpty) {
      _jobs[idx].telegramAccountId = telegramAccountId;
    }
    _jobs[idx].completedAt = DateTime.now();
    await _save();
    notifyListeners();
    pump();
  }

  Future<void> markFailed(String id, String error) async {
    final idx = _jobs.indexWhere((j) => j.id == id);
    if (idx == -1) return;
    _jobs[idx].status = JobStatus.failed;
    _jobs[idx].error = error;
    await _save();
    notifyListeners();
    pump();
  }

  Future<void> retry(String id) async {
    final idx = _jobs.indexWhere((j) => j.id == id);
    if (idx == -1) return;
    _jobs[idx].status = JobStatus.pending;
    _jobs[idx].progress = 0;
    _jobs[idx].error = null;
    await _save();
    notifyListeners();
    pump();
  }

  Future<void> retryAllFailed() async {
    for (final job in _jobs) {
      if (job.status == JobStatus.failed) {
        job.status = JobStatus.pending;
        job.progress = 0;
        job.error = null;
      }
    }
    await _save();
    notifyListeners();
    pump();
  }

  Future<void> remove(String id) async {
    _jobs.removeWhere((j) => j.id == id);
    await _save();
    notifyListeners();
  }

  Future<void> clearCompleted() async {
    _jobs.removeWhere((j) => j.status == JobStatus.completed);
    await _save();
    notifyListeners();
  }

  /// Removes **every** job from the queue — the "clear whole queue" button,
  /// behind its confirmation dialog.
  ///
  /// Uploads already in flight get the same stop signal a pause sends, so
  /// the queue empties instead of quietly draining behind the scenes: each
  /// running job unwinds at its next piece and its slot is released, even
  /// though the job it belonged to is already gone from the list.
  ///
  /// The media index is deliberately untouched. It is what remembers which
  /// files have already been uploaded — clearing it would invite every one
  /// of them back on the next sync, which is the exact duplicate pile-up
  /// this queue keeps clear of.
  Future<void> clearAll() async {
    for (final id in _inFlight) {
      _cancelRequested.add(id);
    }
    final removed = _jobs.length;
    _jobs.clear();
    await _save();
    notifyListeners();
    debugPrint('[Queue] cleared $removed jobs');
  }

  int dailyCountForChannel(String channelId) {
    final today = DateTime.now().toIso8601String().substring(0, 10);
    return _jobs.where((j) =>
      j.channelId == channelId &&
      j.status == JobStatus.completed &&
      j.completedAt != null &&
      j.completedAt!.toIso8601String().substring(0, 10) == today &&
      j.destination == UploadDestination.youtube
    ).length;
  }

  /// Memoized under the same rules as [_completedJobsCache]: Home's
  /// upload-history list sorts the whole queue on every rebuild otherwise.
  ///
  /// Read-only: callers must copy before sorting or splicing.
  List<UploadJob>? _recentJobsCache;

  /// All jobs sorted by most recent activity (completedAt / scheduledDate / added)
  List<UploadJob> get recentJobs => _recentJobsCache ??= (List<UploadJob>.from(_jobs)
    ..sort((a, b) {
      final aDate = a.completedAt ?? a.scheduledDate ?? DateTime(0);
      final bDate = b.completedAt ?? b.scheduledDate ?? DateTime(0);
      return bDate.compareTo(aDate);
    }));

  /// Scheduled jobs grouped by date key (yyyy-MM-dd) for a specific channel.
  /// If channelId is null, returns all channels.
  Map<String, List<UploadJob>> scheduledByDateForChannel(String? channelId) {
    final map = <String, List<UploadJob>>{};
    final filtered = channelId != null
        ? _jobs.where((j) => j.status == JobStatus.scheduled && j.channelId == channelId)
        : _jobs.where((j) => j.status == JobStatus.scheduled);
    for (final j in filtered) {
      final key = j.scheduledDate?.toIso8601String().substring(0, 10) ?? 'unknown';
      map.putIfAbsent(key, () => []).add(j);
    }
    final sorted = <String, List<UploadJob>>{};
    final keys = map.keys.toList()..sort();
    for (final k in keys) {
      sorted[k] = map[k]!;
    }
    return sorted;
  }

  /// All scheduled jobs (for backward compatibility)
  Map<String, List<UploadJob>> get scheduledByDate => scheduledByDateForChannel(null);

  List<UploadJob> get youtubeCompleted =>
      _jobs.where((j) => j.status == JobStatus.completed && j.uploadedToYoutube).toList()
        ..sort((a, b) => (b.completedAt ?? DateTime(0)).compareTo(a.completedAt ?? DateTime(0)));

  List<UploadJob> get telegramCompleted =>
      _jobs.where((j) => j.status == JobStatus.completed && j.uploadedToTelegram).toList()
        ..sort((a, b) => (b.completedAt ?? DateTime(0)).compareTo(a.completedAt ?? DateTime(0)));

  /// Today's YouTube uploads across every channel. Prefer
  /// [todayYoutubeCountForChannel] wherever a channel is selected — the
  /// 15-a-day budget is per channel, so a total is only the right number
  /// when no channel is in view.
  int get todayYoutubeCount => todayYoutubeCountForChannel(null);

  /// Today's Telegram uploads across every account on this device; see
  /// [todayTelegramCountForAccount] for the per-account number.
  int get todayTelegramCount => todayTelegramCountForAccount(null);

  List<String> get folders =>
      _jobs.map((j) => j.folder).whereType<String>().where((f) => f.isNotEmpty).toSet().toList()..sort();

  List<UploadJob> jobsInFolder(String folder) =>
      _jobs.where((j) => j.folder == folder).toList();

  Future<void> setFolder(String jobId, String? folder) async {
    final idx = _jobs.indexWhere((j) => j.id == jobId);
    if (idx == -1) return;
    _jobs[idx].folder = folder;
    await _save();
    notifyListeners();
  }

  Future<void> rescheduleForLater(String jobId, DateTime date) async {
    final idx = _jobs.indexWhere((j) => j.id == jobId);
    if (idx == -1) return;
    _jobs[idx].status = JobStatus.scheduled;
    _jobs[idx].scheduledDate = date;
    _jobs[idx].progress = 0;
    await _save();
    notifyListeners();
  }

  Future<void> resumePending(String jobId) async {
    final idx = _jobs.indexWhere((j) => j.id == jobId);
    if (idx == -1) return;
    if (_jobs[idx].status == JobStatus.scheduled && _jobs[idx].scheduledDate != null) {
      _jobs[idx].status = JobStatus.pending;
      _jobs[idx].scheduledDate = null;
      await _save();
      notifyListeners();
      pump();
    }
  }

  List<UploadJob> get todayYoutubeJobs =>
      _jobs.where((j) =>
        j.status == JobStatus.completed &&
        j.completedAt != null &&
        j.completedAt!.toIso8601String().substring(0, 10) == DateTime.now().toIso8601String().substring(0, 10) &&
        j.uploadedToYoutube
      ).toList()
        ..sort((a, b) => (b.completedAt ?? DateTime(0)).compareTo(a.completedAt ?? DateTime(0)));

  List<UploadJob> get todayTelegramJobs =>
      _jobs.where((j) =>
        j.status == JobStatus.completed &&
        j.completedAt != null &&
        j.completedAt!.toIso8601String().substring(0, 10) == DateTime.now().toIso8601String().substring(0, 10) &&
        j.uploadedToTelegram
      ).toList()
        ..sort((a, b) => (b.completedAt ?? DateTime(0)).compareTo(a.completedAt ?? DateTime(0)));
}
