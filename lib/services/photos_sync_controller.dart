import 'dart:async';

import 'package:flutter/foundation.dart';

import 'photos_scanner.dart';
import 'photos_sync_settings.dart';
import 'photos_sync_store.dart';
import 'shared_album_uploader.dart';
import 'upload_scheduler.dart';

/// Drives iCloud Shared Albums Sync **as a producer**, exactly like
/// `MasterSync`: it discovers, classifies and hands rows to
/// `UploadScheduler.addJobs`, then waits on the queue's own statuses. It
/// never claims a job, never runs an upload, never sets a status and never
/// holds a retry of its own — there is still one queue, one retry path and
/// one persistence blob.
///
/// The batch rule it exists to enforce:
///
/// ```
/// start → fetch oldest N → classify → enqueue → wait for terminal states
///       → fetch next N → … → library exhausted
/// ```
///
/// "Terminal" is `completed` **or** `failed`. A failure is recorded, counted
/// and left for the queue's retry; the batch never waits on it and never
/// hides it.
class PhotosSyncController extends ChangeNotifier {
  PhotosSyncController({
    required this.settings,
    required this.store,
    required this.scheduler,
    required this.poster,
    required this.scanner,
  }) {
    scheduler.addListener(_onSchedulerChanged);
    settings.addListener(_onSettingsChanged);
  }

  final PhotosSyncSettings settings;
  final PhotosSyncStore store;
  final UploadScheduler scheduler;
  final SharedAlbumPoster poster;
  final PhotosLibraryScanner scanner;

  /// Consecutive batch windows that produced nothing eligible. A library of
  /// 10 000 already-uploaded or unclassified items would otherwise spin this
  /// loop forever without ever enqueueing a row.
  static const int _maxEmptyWindows = 5;

  String state = 'idle'; // idle | running | paused
  String phase = 'idle'; // idle | scanning | waiting | finishing
  String lastError = '';

  /// A non-failure line for the card ("Nothing eligible left to sync.").
  /// Kept separate from [lastError] so the UI never paints a completed run
  /// in the failure colour.
  String notice = '';
  int batchNumber = 0;
  int submittedInBatch = 0;
  DateTime? startedAt;
  DateTime? endedAt;

  /// Cached counts for the cards; refreshed on start, on each batch and on
  /// every queue notification that changes a photos job.
  int eligibleTotal = 0;
  int unclassifiedTotal = 0;

  bool _busy = false;
  bool _batchInFlight = false;
  bool _disposed = false;
  String _activeBatchId = '';
  int _emptyWindows = 0;
  int _sessionProcessed = 0;
  int _sessionSucceeded = 0;
  int _sessionFailed = 0;
  int _sessionBatches = 0;

  bool get isRunning => state == 'running';
  bool get isPaused => state == 'paused';
  bool get isIdle => state == 'idle';

  /// Whether Start may be pressed: both albums chosen and reachable.
  Future<String?> validateDestinations() async {
    if (!settings.destinationsReady) {
      return 'Choose both shared albums in Photos Sync Settings first.';
    }
    final problems = <String>[];
    for (final entry in {
      'iPhone Shared Album': settings.iphoneAlbumId,
      'Others Shared Album': settings.othersAlbumId,
    }.entries) {
      try {
        final info = await poster.checkAlbum(entry.value);
        if (info == null) {
          problems.add('${entry.key} is no longer accessible — reconfigure it.');
        }
        // `canAdd` is deliberately *not* a blocker. Apple's capability flag
        // has been observed answering false for an album this app can post
        // into, so refusing to start on it would disable the feature on a
        // hint; the post itself reports the real answer, with the exception
        // caught in the native bridge.
      } catch (e) {
        problems.add('${entry.key} could not be verified: $e');
      }
    }
    return problems.isEmpty ? null : problems.join('\n');
  }

  // ---------------------------------------------------------------- controls

  Future<bool> start() async {
    if (isRunning) return false;
    lastError = '';

    if (!await scanner.ensurePermission()) {
      lastError = 'Photos access is required. Enable it in Settings.';
      notifyListeners();
      return false;
    }
    final configError = await validateDestinations();
    if (configError != null) {
      lastError = configError;
      notifyListeners();
      return false;
    }

    if (startedAt == null) startedAt = DateTime.now();
    state = 'running';
    phase = 'scanning';
    _emptyWindows = 0;
    batchNumber = store.session.batchNumber;
    _sessionProcessed = 0;
    _sessionSucceeded = 0;
    _sessionFailed = 0;
    _sessionBatches = 0;
    endedAt = null;
    _persistSession();
    notifyListeners();

    // A restart resumes the session's own numbering and cursor rather than
    // starting over — the checkpoint is in the store, not in this object.
    if (settings.retryFailed) await _retryPhotosFailures();
    await _refreshTotals();

    // A batch queued before a Stop may still be draining in the queue.
    // Submitting a second one now would overwrite `_activeBatchId` and
    // orphan the first, so the listener waits on the old batch and opens
    // the next one the moment it reaches terminal states.
    if (_batchInFlight) {
      phase = 'waiting';
      notifyListeners();
      _onSchedulerChanged(); // may have gone terminal while we awaited
      return true;
    }
    unawaited(_submitNextBatch());
    return true;
  }

  /// Pause = *stop adding batches*. Jobs already in the queue keep running
  /// to their own terminal states, pending work stays pending, and nothing
  /// unrelated to photos is touched.
  void pause() {
    if (!isRunning) return;
    state = 'paused';
    phase = 'paused';
    _persistSession();
    notifyListeners();
  }

  Future<void> resume() async {
    if (!isPaused) return;
    state = 'running';
    phase = _batchInFlight ? 'waiting' : 'scanning';
    _persistSession();
    notifyListeners();
    if (!_batchInFlight) unawaited(_submitNextBatch());
  }

  /// Stop = stop scheduling new photos jobs. Nothing already queued is
  /// cancelled, nothing uploaded is forgotten, and the cursor stays where it
  /// was so a later Start picks up from the last safe checkpoint.
  void stop() {
    if (isIdle) return;
    state = 'idle';
    phase = 'idle';
    endedAt = DateTime.now();
    _recordSessionIfAny();
    _persistSession();
    notifyListeners();
  }

  /// Queue-level retry for photos failures only — a Telegram or YouTube
  /// failure is not this feature's business.
  Future<void> retryFailed() async {
    final failed = scheduler.sharedAlbumJobs
        .where((j) => j.status == JobStatus.failed)
        .toList();
    for (final job in failed) {
      await scheduler.retry(job.id);
    }
    notifyListeners();
  }

  Future<void> retryOne(String jobId) => scheduler.retry(jobId);

  /// "Skip": drop the job but remember nothing was posted, so the item stays
  /// eligible for a later pass instead of being silently marked done. The
  /// press itself is counted — it is a deliberate "not now" and belongs in
  /// the skipped total.
  Future<void> skipOne(String jobId) async {
    store.noteSkipped(1);
    await scheduler.remove(jobId);
  }

  /// Re-checks one shelved item's metadata after a transient failure.
  Future<void> reclassify(String assetId) async {
    try {
      final meta = await poster.read(assetId);
      if (meta.hasModel) {
        final verdict = PhotosLibraryScanner.classifyCameraModel(meta.model);
        store.applyClassifications({assetId: verdict.name});
      }
    } catch (e) {
      debugPrint('[PhotosSync] reclassify failed: $e');
    }
    notifyListeners();
  }

  // ------------------------------------------------------------ batch engine

  /// Runs batch windows until one enqueues work, the library is exhausted, or
  /// something goes wrong.
  ///
  /// A window can legitimately come back empty — everything in it already
  /// uploaded, was filtered out, or is sitting on the unclassified shelf — so
  /// this **loops** rather than returning. `_busy` guards the whole loop, not
  /// one window, which is what stops two notifications from opening two
  /// windows at once.
  Future<void> _submitNextBatch() async {
    if (_disposed || _busy || !isRunning) return;
    _busy = true;
    try {
      while (isRunning) {
        final outcome = await _oneBatch();
        if (outcome != _BatchOutcome.tryAgain) break;
      }
    } finally {
      _busy = false;
    }
    // The queue may already have finished every job of the batch we just
    // submitted while `_busy` was held — check once more, from outside the
    // guard, so that case cannot strand the run. Settling also happens when
    // the user stopped mid-scan: those completions still belong in the
    // ledger and the counts, even though no new batch will follow them.
    if (_batchInFlight) {
      if (isRunning) {
        unawaited(Future<void>(_onSchedulerChanged));
      } else {
        _settleBatchIfDone();
      }
    }
  }

  Future<_BatchOutcome> _oneBatch() async {
    phase = 'scanning';
    notifyListeners();

    // Read once, here: a batch-size change applies to the *next* batch and
    // never disturbs one already running.
    final size = settings.batchSize;
    final result = await scanner.nextBatch(
      startPage: store.cursor,
      batchSize: size,
    );

    if (!result.ok) {
      lastError = result.failed ?? 'Could not read the Photos library.';
      state = 'paused';
      phase = 'paused';
      _persistSession();
      notifyListeners();
      return _BatchOutcome.stop;
    }

    store.setCursor(result.nextPage);

    if (result.rows.isEmpty) {
      if (result.exhausted) {
        _finish();
        return _BatchOutcome.stop;
      }
      _emptyWindows++;
      if (_emptyWindows >= _maxEmptyWindows) {
        _finish('Nothing eligible left to sync.');
        return _BatchOutcome.stop;
      }
      // Everything in that window was already uploaded, filtered out or
      // waiting on a classification decision — carry on further in.
      return _BatchOutcome.tryAgain;
    }
    _emptyWindows = 0;

    final nextBatch = batchNumber + 1;
    final batchId = 'photos-$nextBatch';
    final rows = [
      for (final item in result.rows) item.toQueueRow(batchNumber: nextBatch),
    ];

    // The queue's own enqueue, with its own dedup: an asset that already has
    // a photos job, or is already confirmed in the ledger, never gets a
    // second one.
    final accepted = await scheduler.addJobs(
      rows,
      '',
      '',
      destination: UploadDestination.sharedAlbum,
    );

    // Rows the queue refused were already known — a job for the same asset,
    // or a ledger confirmation from an earlier run. They are real skips, so
    // they go in the Overall Progress count instead of vanishing between
    // "eligible" and "uploaded".
    store.noteSkipped(rows.length - accepted.length);

    batchNumber = nextBatch;
    _activeBatchId = batchId;
    submittedInBatch = accepted.length;
    _sessionBatches++;
    _persistSession();

    if (accepted.isEmpty) {
      // Everything was refused as already-known. Report no batch and keep
      // walking rather than stalling on a batch that never existed.
      notice = 'Nothing new to queue in this window.';
      notifyListeners();
      return result.exhausted ? _BatchOutcome.finish : _BatchOutcome.tryAgain;
    }

    _batchInFlight = true;
    phase = 'waiting';
    notifyListeners();
    return _BatchOutcome.enqueued;
  }

  /// Called on every queue notification: keep the ledger and the card honest,
  /// and advance the batch loop when the submitted batch goes terminal.
  ///
  /// Settling is deliberately **not** gated on [isRunning] — photos jobs
  /// queued before a Pause or a Stop keep running, and a completion that
  /// lands after the run was stopped is still a confirmed post that must
  /// reach the ledger and the counts. Only *advancing* (opening the next
  /// batch, or pausing when auto-continue is off) needs a live run.
  ///
  /// Notifying on every queue change is what keeps the card fresh while
  /// idle: an early return here used to freeze the whole card the moment a
  /// run ended, even though jobs were still finishing underneath it.
  void _onSchedulerChanged() {
    if (_disposed) return;
    final settled = !_busy && _settleBatchIfDone();
    notifyListeners();

    if (!settled || !isRunning) return;
    if (settings.autoContinue) {
      // Deferred: this runs inside the scheduler's notifyListeners, and
      // submitting from in there would re-enter the funnel mid-claim.
      unawaited(Future<void>(() => _submitNextBatch()));
    } else {
      state = 'paused';
      phase = 'paused';
      _persistSession();
      notifyListeners();
    }
  }

  /// Records the submitted batch's results if the queue has finished it.
  ///
  /// Returns whether a batch was settled. Safe to call at any point outside
  /// an active scan — it only reads the queue and writes the ledger, never
  /// submits anything — which is what lets a completion that lands while a
  /// scan holds `_busy`, or after the user stopped the run, still be
  /// recorded instead of being dropped on the floor.
  bool _settleBatchIfDone() {
    if (_disposed || !_batchInFlight) return false;
    if (scheduler.sharedAlbumBatchUnfinished(_activeBatchId)) return false;
    _batchInFlight = false;
    _tallyActiveBatch();
    return true;
  }

  void _tallyActiveBatch() {
    final jobs = scheduler.sharedAlbumBatch(_activeBatchId);
    for (final job in jobs) {
      _sessionProcessed++;
      if (job.status == JobStatus.completed) {
        _sessionSucceeded++;
        if (job.photosAlbumId != null) {
          store.markUploaded(job.assetId, job.photosAlbumId!);
        }
      } else if (job.status == JobStatus.failed) {
        _sessionFailed++;
      }
    }
    _refreshTotals();
  }

  Future<void> _retryPhotosFailures() async {
    final failed = scheduler.sharedAlbumJobs
        .where((j) => j.status == JobStatus.failed)
        .toList();
    for (final job in failed) {
      await scheduler.retry(job.id);
    }
  }

  void _finish([String reason = '']) {
    state = 'idle';
    phase = 'idle';
    endedAt = DateTime.now();
    if (reason.isNotEmpty) {
      notice = reason;
    } else if (_sessionFailed > 0) {
      // Never claim an unqualified success over a run that recorded
      // failures — the counts have to be honest.
      notice = 'Finished: $_sessionSucceeded uploaded, $_sessionFailed failed.';
    } else {
      notice = 'All photos and videos synced successfully!';
    }
    _recordSessionIfAny();
    // The walk reached the end — send the cursor home so a later Start
    // re-walks from the top and picks up photos added since. The ledger and
    // the stored classifications short-circuit every item already decided,
    // so that re-walk costs page fetches, not native metadata reads.
    store.setCursor(0);
    _persistSession();
    unawaited(_refreshTotals());
    notifyListeners();
  }

  void _recordSessionIfAny() {
    if (startedAt == null || _sessionBatches == 0) return;
    store.addHistory(
      PhotosSessionSummary(
        startedAt: startedAt!,
        endedAt: endedAt ?? DateTime.now(),
        processed: _sessionProcessed,
        succeeded: _sessionSucceeded,
        failed: _sessionFailed,
        batches: _sessionBatches,
        batchSize: settings.batchSize,
      ),
    );
    startedAt = null;
  }

  void _persistSession() {
    store.setSession(
      PhotosSessionSnapshot(
        state: state,
        batchNumber: batchNumber,
        startedAt: startedAt,
        endedAt: endedAt,
        submittedInBatch: submittedInBatch,
        lastError: lastError,
      ),
    );
  }

  void _onSettingsChanged() {
    // A media-type change alters which assets are eligible, so the cached
    // path must be dropped before the next count or scan.
    scanner.invalidateLibrary();
    notifyListeners();
  }

  Future<void> _refreshTotals() async {
    eligibleTotal = await scanner.countEligible();
    unclassifiedTotal = store.unclassified.length;
    notifyListeners();
  }

  // ------------------------------------------------------------------ stats

  /// The numbers the Overall Progress card shows.
  PhotosSyncCounts get counts {
    final jobs = scheduler.sharedAlbumJobs;
    var completed = 0;
    var failed = 0;
    var inProgress = 0;
    var pending = 0;
    for (final j in jobs) {
      switch (j.status) {
        case JobStatus.completed:
          completed++;
        case JobStatus.failed:
          failed++;
        case JobStatus.uploading:
          inProgress++;
        case JobStatus.pending:
        case JobStatus.scheduled:
          pending++;
      }
    }
    final uploaded = store.uploaded.length;
    return PhotosSyncCounts(
      totalEligible: eligibleTotal,
      uploaded: uploaded,
      completedInQueue: completed,
      failed: failed,
      inProgress: inProgress,
      pending: pending,
      remaining: eligibleTotal > 0
          ? (eligibleTotal - uploaded).clamp(0, eligibleTotal)
          : pending + inProgress,
      skipped: store.skipped,
      unclassified: store.unclassified.length,
    );
  }

  /// Per-destination breakdown: identified (a job exists for that album),
  /// uploaded (queue-completed plus anything the ledger remembers after a
  /// queue clear), pending, failed.
  PhotosDestinationStats statsFor(bool isIphone) {
    final albumId = isIphone ? settings.iphoneAlbumId : settings.othersAlbumId;
    final jobs = scheduler.sharedAlbumJobs.where(
      (j) => j.photosAlbumId == albumId,
    );
    var uploaded = 0;
    var pending = 0;
    var failed = 0;
    var identified = 0;
    for (final j in jobs) {
      identified++;
      switch (j.status) {
        case JobStatus.completed:
          uploaded++;
        case JobStatus.failed:
          failed++;
        case JobStatus.pending:
        case JobStatus.scheduled:
        case JobStatus.uploading:
          pending++;
      }
    }
    // A cleared queue must not make the ledger's confirmations vanish from
    // the report.
    for (final entry in store.uploaded.entries) {
      if (entry.value != albumId) continue;
      final inQueue = jobs.any((j) => j.assetId == entry.key);
      if (!inQueue) {
        uploaded++;
        identified++;
      }
    }
    return PhotosDestinationStats(
      albumName: settings.albumNameFor(isIphone),
      identified: identified,
      uploaded: uploaded,
      pending: pending,
      failed: failed,
    );
  }

  /// The current batch's own numbers, straight off the queue.
  PhotosBatchStats get currentBatch {
    if (_activeBatchId.isEmpty || batchNumber == 0) {
      return PhotosBatchStats.empty(batchNumber);
    }
    final jobs = scheduler.sharedAlbumBatch(_activeBatchId);
    var completed = 0;
    var failed = 0;
    var active = 0;
    for (final j in jobs) {
      switch (j.status) {
        case JobStatus.completed:
          completed++;
        case JobStatus.failed:
          failed++;
        case JobStatus.uploading:
          active++;
        case JobStatus.pending:
        case JobStatus.scheduled:
          break;
      }
    }
    return PhotosBatchStats(
      batchNumber: batchNumber,
      size: submittedInBatch,
      completed: completed,
      failed: failed,
      active: active,
      destination: settings.albumNameFor(true),
      status: switch (phase) {
        'scanning' => 'Fetching',
        'waiting' => active > 0 ? 'Uploading' : 'Finishing',
        'paused' => 'Paused',
        _ => 'Idle',
      },
    );
  }

  /// Photos failures, richest-first, for the Failed section.
  List<PhotosFailure> get failures => [
    for (final j in scheduler.sharedAlbumJobs.where(
      (j) => j.status == JobStatus.failed,
    ))
      PhotosFailure(
        jobId: j.id,
        fileName: j.sourceFileName ?? j.displayName,
        createdAt: j.photosCreatedAt != null
            ? DateTime.tryParse(j.photosCreatedAt!)
            : null,
        cameraModel: j.photosCameraModel ?? '',
        destination: j.photosAlbumName ?? '',
        error: j.error ?? 'Unknown error',
        canRetry: true,
      ),
  ];

  /// A batch loop can still be in flight when this is disposed — the shell
  /// tears the controller down while a deferred `_submitNextBatch` may be
  /// queued behind it — so a late notification must be dropped rather than
  /// trip `ChangeNotifier`'s disposed assertion.
  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    scheduler.removeListener(_onSchedulerChanged);
    settings.removeListener(_onSettingsChanged);
    super.dispose();
  }
}

/// What one batch window produced.
enum _BatchOutcome {
  /// Rows were queued; wait for the queue to finish them.
  enqueued,

  /// Nothing eligible there — walk further into the library.
  tryAgain,

  /// The run is over (exhausted or stopped).
  finish,

  /// Something went wrong; the run is paused with [lastError] set.
  stop,
}

class PhotosSyncCounts {
  const PhotosSyncCounts({
    required this.totalEligible,
    required this.uploaded,
    required this.completedInQueue,
    required this.failed,
    required this.inProgress,
    required this.pending,
    required this.remaining,
    required this.skipped,
    required this.unclassified,
  });

  final int totalEligible;
  final int uploaded;
  final int completedInQueue;
  final int failed;
  final int inProgress;
  final int pending;
  final int remaining;
  final int skipped;
  final int unclassified;

  int get done => uploaded;
}

class PhotosDestinationStats {
  const PhotosDestinationStats({
    required this.albumName,
    required this.identified,
    required this.uploaded,
    required this.pending,
    required this.failed,
  });

  final String albumName;
  final int identified;
  final int uploaded;
  final int pending;
  final int failed;
}

class PhotosBatchStats {
  const PhotosBatchStats({
    required this.batchNumber,
    required this.size,
    required this.completed,
    required this.failed,
    required this.active,
    required this.destination,
    required this.status,
  });

  const PhotosBatchStats.empty(int batchNumber)
    : this(
        batchNumber: batchNumber,
        size: 0,
        completed: 0,
        failed: 0,
        active: 0,
        destination: '',
        status: 'Idle',
      );

  final int batchNumber;
  final int size;
  final int completed;
  final int failed;
  final int active;
  final String destination;
  final String status;

  int get remaining => (size - completed - failed).clamp(0, size);
  int get done => completed + failed;
}

class PhotosFailure {
  const PhotosFailure({
    required this.jobId,
    required this.fileName,
    required this.createdAt,
    required this.cameraModel,
    required this.destination,
    required this.error,
    required this.canRetry,
  });

  final String jobId;
  final String fileName;
  final DateTime? createdAt;
  final String cameraModel;
  final String destination;
  final String error;
  final bool canRetry;
}
