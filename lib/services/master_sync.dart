import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:intl/intl.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'account_manager.dart';
import 'media_index.dart';
import 'upload_scheduler.dart';

/// One category the profile page can sync on its own.
///
/// Each value is a complete instruction — where its uploads go, what to ask
/// the photo library for, and which asset types it takes — so the button, the
/// scan and the queue all read the same definition instead of repeating it.
enum SyncTarget {
  telegramVideos('Telegram videos'),
  telegramPhotos('Telegram photos'),
  telegramFiles('Telegram files'),
  youtubeVideos('YouTube videos');

  const SyncTarget(this.label);

  final String label;
}

/// Which destinations an asset still needs a job for.
class MasterSyncPlan {
  const MasterSyncPlan({required this.youtube, required this.telegram});

  final bool youtube;
  final bool telegram;

  bool get isEmpty => !youtube && !telegram;
}

/// One category's local gallery measured against its destination: how many
/// local items already have a copy up there, and how many still do not.
///
/// Produced by [MasterSync.refreshCounts] purely from a local gallery scan
/// plus the queue/media index — no network — so it is cheap enough to refresh
/// on a timer. Both numbers are deliberately nullable *at the map level*
/// rather than here: a category whose counts have never been computed is
/// absent from the map (rendered as "—"), because a permission denial must
/// never be displayed as "0 pending, 0 uploaded".
class SyncCategoryCounts {
  const SyncCategoryCounts({required this.uploaded, required this.pending});

  /// Local items of this category that already have a job on — or an index
  /// record for — the destination, i.e. the "already uploaded" side.
  final int uploaded;

  /// Local items of this category with nothing on the destination: exactly
  /// what the next sync would queue for it.
  final int pending;

  @override
  String toString() => 'uploaded: $uploaded, pending: $pending';
}

/// What one pass of [MasterSync.syncNow] or [MasterSync.syncTarget] did, so
/// the profile page can show something more useful than "it ran".
class MasterSyncResult {
  const MasterSyncResult({
    required this.youtubeAdded,
    required this.telegramAdded,
    this.skipped = 0,
    this.heldBack = 0,
    this.error,
  });

  final int youtubeAdded;
  final int telegramAdded;

  /// Assets that belonged to this sync's category but already had a job on
  /// its destination — the "already uploaded" half of what someone is asking
  /// about when they press a sync button. Assets held back by the YouTube
  /// queue cap are counted in here too (nothing was added for them either),
  /// which is why the status line subtracts [heldBack] before calling the
  /// rest "already uploaded".
  final int skipped;

  /// Assets the scan found but the pass deliberately did not queue, because
  /// the YouTube queue was already at its 5-day cap — see
  /// [UploadScheduler.youtubeSyncQueueCap].
  ///
  /// Zero on every Telegram path and whenever the cap had room. Distinguished
  /// from [skipped] so the profile page can say "queue full, waiting" rather
  /// than the lie "already uploaded" for work that has not gone up yet.
  final int heldBack;

  final String? error;

  bool get ok => error == null;

  /// How many jobs this pass put in the queue, across both destinations.
  int get added => youtubeAdded + telegramAdded;
}

/// What one gallery scan found: the assets worth queueing, oldest first, and
/// how many belonged to that category but were already covered.
typedef ScanResult = ({List<AssetEntity> assets, int covered});

/// The app-wide "send everything automatically" switch, plus one on/off
/// toggle per category on the profile page.
///
/// Every path through here obeys the same three rules:
///
///  * only assets with **no job on that destination** are queued — pressing
///    "Telegram videos" twice must not duplicate anything, and a video that
///    is already on Telegram is never queued again;
///  * the queue is filled **oldest first**, so clips that have waited longest
///    go up first and YouTube's 15-a-day budget is spent on the backlog
///    before today's shots;
///  * YouTube jobs past today's cap are not dropped — [UploadScheduler.addJobs]
///    schedules them onto the following days, while Telegram has no cap and
///    everything lands as pending at once.
class MasterSync extends ChangeNotifier {
  MasterSync({required this.scheduler, required this.accounts});

  static const String _prefsKey = 'master_sync_enabled';

  /// Prefix for the per-category switches, so "Telegram photos: off" survives
  /// a restart like the master switch does.
  static const String _targetPrefsPrefix = 'master_sync_target_';

  /// How often the gallery is re-scanned while the switch is on, so a video
  /// shot after the last pass still finds its way up without anyone tapping
  /// anything.
  static const Duration _interval = Duration(minutes: 15);

  final UploadScheduler scheduler;
  final AccountManager accounts;

  bool _enabled = false;
  bool _running = false;
  SyncTarget? _runningTarget;
  DateTime? _lastRun;
  int _lastYoutube = 0;
  int _lastTelegram = 0;
  String? _lastError;
  Timer? _timer;

  /// Last computed [SyncCategoryCounts] per category. A category that is
  /// absent has never produced numbers (permission denied, or the first
  /// scan has not finished) and must be shown as unknown, not as zeros.
  final Map<SyncTarget, SyncCategoryCounts> _counts = {};

  /// When [_counts] was last written, so the page can say how fresh the
  /// numbers are. Stays null while the counts are still unknown.
  DateTime? _countsAt;

  /// Set while [refreshCounts] is walking the gallery, so the startup pass
  /// and a post-sync refresh (or a manual one) cannot interleave over one
  /// map and publish a half-written answer.
  bool _counting = false;

  /// The counts' own timer. [_timer] above only exists while the master
  /// switch is on, but the statistics have to keep up even when sync is
  /// off — otherwise the numbers counted at startup quietly rot.
  Timer? _countsTimer;

  /// Per-target outcomes, so each toggle can report its own last run instead
  /// of one line that only describes whichever category ran last.
  final Map<SyncTarget, MasterSyncResult> _lastTargetResults = {};
  final Map<SyncTarget, DateTime> _lastTargetRuns = {};

  /// Categories switched off. Everything starts off, so nothing is ever
  /// synced by default — a category only runs once its saved state says on.
  final Set<SyncTarget> _disabledTargets = Set.of(SyncTarget.values);

  /// Set on dispose so an in-flight pass cannot notify a dead listener —
  /// a sync spans platform calls that outlive the shell if the app is closed
  /// while a scan runs.
  bool _disposed = false;

  bool get enabled => _enabled;
  bool get running => _running;

  /// The category currently being scanned/queued, or null when idle. Drives
  /// the spinner on the one toggle that is working.
  SyncTarget? get runningTarget => _runningTarget;
  DateTime? get lastRun => _lastRun;
  int get lastYoutubeAdded => _lastYoutube;
  int get lastTelegramAdded => _lastTelegram;
  String? get lastError => _lastError;

  MasterSyncResult? lastResultFor(SyncTarget target) =>
      _lastTargetResults[target];

  DateTime? lastRunFor(SyncTarget target) => _lastTargetRuns[target];

  /// The counted state of one category, or null when it is still unknown —
  /// permission was refused, or no pass has finished yet. The page renders
  /// null as "—": reporting 0/0 instead would read as "everything uploaded",
  /// the exact opposite of "we could not look".
  SyncCategoryCounts? countsFor(SyncTarget target) => _counts[target];

  /// When [countsFor] last changed, or null while nothing has been counted.
  DateTime? get countsAt => _countsAt;

  /// Whether a counting pass is in flight right now — lets the page show a
  /// tiny spinner instead of a frozen number while the first scan runs.
  bool get counting => _counting;

  /// The category with the most recent run, for the single status line under
  /// the buttons.
  SyncTarget? get lastSyncedTarget {
    SyncTarget? newest;
    DateTime? at;
    for (final entry in _lastTargetRuns.entries) {
      if (at == null || entry.value.isAfter(at)) {
        at = entry.value;
        newest = entry.key;
      }
    }
    return newest;
  }

  Future<void> init() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(_prefsKey) ?? false;
      _disabledTargets.clear();
      for (final target in SyncTarget.values) {
        // Off unless the stored state says on: a category only syncs when
        // the user has actually turned it on, and that choice is kept.
        final on = prefs.getBool('$_targetPrefsPrefix${target.name}') ?? false;
        if (!on) _disabledTargets.add(target);
      }
    } catch (e) {
      debugPrint('[MasterSync] could not read stored state: $e');
      _enabled = false;
      // The stored state could not be read, so nothing may claim to be on.
      _disabledTargets
        ..clear()
        ..addAll(SyncTarget.values);
    }
    _restartTimer();
    // Counting is unconditional: the Home page's pending/uploaded figures
    // are asked about the phone, not about a switch, so they have to exist
    // even when master sync and every category are off. Counting only reads
    // — it queues nothing — and a denied permission leaves the numbers
    // unknown rather than zero.
    unawaited(refreshCounts());
    // The master timer is created only while the switch is on; counts get
    // their own timer so they keep time in both states. Runs every [_interval]
    // regardless of [_enabled], which is what stops the startup numbers from
    // going stale after a few hours of shooting new clips.
    _countsTimer?.cancel();
    _countsTimer = Timer.periodic(_interval, (_) => unawaited(refreshCounts()));
    _notify();
    // The switch is a promise that everything missing gets queued, and a
    // restart is exactly when things went missing.
    if (_enabled) unawaited(syncNow());
  }

  /// Whether [target] is switched on. Categories default to off: only a
  /// saved "on" state turns one on, so a fresh install syncs nothing until
  /// a toggle is switched on.
  bool targetEnabled(SyncTarget target) => !_disabledTargets.contains(target);

  /// Turns one category's toggle on or off and persists it. Off means the
  /// automatic pass skips that category entirely; on means it is queued again
  /// from the next pass on.
  Future<void> setTargetEnabled(SyncTarget target, bool value) async {
    final changed =
        value ? _disabledTargets.remove(target) : _disabledTargets.add(target);
    if (!changed) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('$_targetPrefsPrefix${target.name}', value);
    } catch (e) {
      debugPrint('[MasterSync] could not persist $target state: $e');
    }
    _notify();
  }

  Future<void> setEnabled(bool value) async {
    if (_enabled == value) return;
    _enabled = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_prefsKey, value);
    } catch (e) {
      debugPrint('[MasterSync] could not persist state: $e');
    }
    _restartTimer();
    _notify();
    if (_enabled) unawaited(syncNow());
  }

  void _restartTimer() {
    _timer?.cancel();
    if (!_enabled || _disposed) return;
    _timer = Timer.periodic(_interval, (_) => unawaited(syncNow()));
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    // The counts timer outlives no one: an in-flight pass checks
    // [_disposed] between scans, but the timer itself must stop with the
    // shell so it cannot wake a dead notifier.
    _countsTimer?.cancel();
    super.dispose();
  }

  // ------------------------------------------------------------ counting

  /// Recomputes [countsFor] for **all four** categories by scanning the local
  /// gallery and checking each asset against the app's record of the remote
  /// side — the queue plus the [MediaIndex] — exactly like a sync does, but
  /// with no network and nothing queued.
  ///
  /// Two deliberate limits on the answer:
  ///
  ///  * **No permission means no numbers.** A refused permission leaves the
  ///    counts unknown (absent → rendered "—") instead of writing zeros:
  ///    "0 pending, 0 uploaded" would read as "everything is already up",
  ///    which is the opposite of "we were not allowed to look".
  ///  * **It is a full walk, not a slice.** [_collect] covers every asset of
  ///    the category, so `pending` is the exact number of files the next
  ///    sync would queue and `uploaded` the exact number already up — not a
  ///    floor cut off at some arbitrary batch size. The numbers describe
  ///    what the next sync would actually do.
  ///
  /// Safe to fire from anywhere (startup, the periodic timer, straight after
  /// a sync): overlapping runs are refused by [_counting], and a pass that
  /// finds nothing new notifies no one, so the 15-minute tick costs nothing
  /// when nothing has moved.
  Future<void> refreshCounts() async {
    if (_disposed || _counting) return;
    _counting = true;
    var changed = false;
    // Whether this pass got as far as walking the library. A pass that never
    // got permission produced no numbers *and* nothing for the page to react
    // to, so it stays silent — see the notify at the end.
    var walked = false;
    try {
      final permission = await PhotoManager.requestPermissionExtend();
      // Leave whatever is known (probably nothing) untouched — see above.
      if (!permission.isAuth) return;
      walked = true;

      // Coverage reads the media index; a fresh launch would otherwise
      // count every uploaded file as pending until it finished loading.
      await MediaIndex.instance.ensureLoaded();
      // The three Telegram targets share one destination, so both covered
      // sets are built once here rather than once per category.
      final ytCovered = _coveredIds(UploadDestination.youtube);
      final tgCovered = _coveredIds(UploadDestination.telegram);

      for (final target in SyncTarget.values) {
        final scan = await _collect(
          type: requestTypeFor(target),
          matches: (asset) => assetMatches(target, asset.type),
          covered: destinationFor(target) == UploadDestination.youtube
              ? ytCovered
              : tgCovered,
        );
        // The shell may have gone while the gallery was being paged.
        if (_disposed) return;
        final next = SyncCategoryCounts(
          uploaded: scan.covered,
          pending: scan.assets.length,
        );
        final prev = _counts[target];
        if (prev == null ||
            prev.uploaded != next.uploaded ||
            prev.pending != next.pending) {
          _counts[target] = next;
          changed = true;
        }
      }
      if (changed) _countsAt = DateTime.now();
    } catch (e) {
      // Counting is a convenience; a platform failure must not surface as
      // an unhandled future error, it just leaves the numbers as they were.
      debugPrint('[MasterSync] count pass failed: $e');
    } finally {
      _counting = false;
    }
    // After _counting is cleared, so a listener that reacts by asking for
    // another pass does not find itself refused.
    //
    // Two reasons to notify, and no more:
    //
    //  * something moved — a pass that found nothing new stays silent, so
    //    the 15-minute tick costs no rebuild at all when no file has
    //    changed hands;
    //  * a walk was attempted and produced no numbers at all — that is the
    //    only state where the page draws a spinner driven by [counting],
    //    and without this the spinner would wait for some unrelated
    //    notification to turn off.
    //
    // A pass that never got permission falls into neither: it produced
    // nothing the page is waiting for, and notifying it here would leak a
    // background scan's event into callers counting their own notifications.
    if (changed || (walked && _counts.isEmpty)) _notify();
  }

  // ------------------------------------------------------------ one target

  /// Where [target]'s uploads go. Everything but YouTube is Saved Messages.
  static UploadDestination destinationFor(SyncTarget target) =>
      target == SyncTarget.youtubeVideos
          ? UploadDestination.youtube
          : UploadDestination.telegram;

  /// What [target] takes from the gallery. `other`-typed files ride along
  /// with audio when the whole library is asked for, which is how the Local
  /// page's Files tab already defines itself.
  static bool assetMatches(SyncTarget target, AssetType type) =>
      switch (target) {
        SyncTarget.telegramVideos || SyncTarget.youtubeVideos =>
          type == AssetType.video,
        SyncTarget.telegramPhotos => type == AssetType.image,
        SyncTarget.telegramFiles =>
          type == AssetType.audio || type == AssetType.other,
      };

  /// What to ask the photo library for. Narrowing the request keeps a photos
  /// pass from paging through every video on the device first.
  static RequestType requestTypeFor(SyncTarget target) => switch (target) {
        SyncTarget.telegramVideos || SyncTarget.youtubeVideos =>
          RequestType.video,
        SyncTarget.telegramPhotos => RequestType.image,
        SyncTarget.telegramFiles => RequestType.all,
      };

  /// The rule for one asset, used by the automatic switch.
  ///
  /// YouTube only takes video, and a destination is only queued when nothing
  /// is already going there — a job in flight or a finished upload both mean
  /// "already covered", so re-syncing can never duplicate work.
  static MasterSyncPlan planFor({
    required bool isVideo,
    required bool hasYoutubeJob,
    required bool hasTelegramJob,
  }) =>
      MasterSyncPlan(
        youtube: isVideo && !hasYoutubeJob,
        telegram: !hasTelegramJob,
      );

  /// Asset ids that are already spoken for on [destination]: they have a
  /// job in the queue — in flight, scheduled, failed waiting for its retry,
  /// or finished with its copy still there — **or** the durable media index
  /// says the file was uploaded and the queue has since forgotten it (a
  /// cleared queue must not turn every sync into a re-upload).
  ///
  /// Anything in here is skipped by every sync path: "not uploaded yet"
  /// means *no job at all*, because a failed job is already sitting in the
  /// queue where it can be retried — queueing it again would only put a
  /// duplicate next to it. [UploadScheduler.addJobs] re-checks the same
  /// rule at insert time, so a scan whose answer went stale mid-walk still
  /// cannot produce a duplicate.
  Set<String> _coveredIds(UploadDestination destination) => {
        for (final j in scheduler.jobs)
          if (destination == UploadDestination.telegram
              ? j.uploadedToTelegram
              : j.uploadedToYoutube)
            j.assetId,
        for (final i in MediaIndex.instance.entries)
          if (i.assetId != null &&
              (destination == UploadDestination.telegram
                  ? i.telegramMessageIds.isNotEmpty
                  : (i.youtubeVideoId?.isNotEmpty ?? false)))
            i.assetId!,
      };

  /// How many *more* YouTube jobs a sync may put in the queue right now:
  /// the 5-day cap ([UploadScheduler.youtubeSyncQueueCap]) minus the YouTube
  /// jobs still waiting (pending, uploading, scheduled or failed).
  ///
  /// Why the cap exists: a phone with ten years of clips must not land 10000
  /// scheduled rows the moment the toggle goes on — with 15 a day that is
  /// years of dates nobody asked for and a queue nobody can read. Five days
  /// is roughly what a person can see coming, and the room refills by itself:
  /// as each day is spent, its completed jobs stop counting, so the next pass
  /// tops the queue back up to 75. Nothing is ever un-queued — a result of 0
  /// (or less) simply means "queue nothing this time".
  ///
  /// Both paths that queue YouTube from a sync — the per-category
  /// [_runTarget] and the YouTube half of [syncNow] — read *this* method, at
  /// the moment they are about to write, so they cannot disagree about how
  /// much room is left, and toggling a category off and on tops the queue up
  /// rather than adding another 75.
  int _youtubeRoom() =>
      UploadScheduler.youtubeSyncQueueCap - scheduler.queuedYoutubeCount();

  /// Queues one category, oldest first.
  ///
  /// Safe to call any time: a pass that is already running is refused with an
  /// error the row can show, rather than interleaving two scans over one
  /// job list.
  Future<MasterSyncResult> syncTarget(SyncTarget target) async {
    if (_running) {
      return const MasterSyncResult(
        youtubeAdded: 0,
        telegramAdded: 0,
        error: 'Another sync is already running',
      );
    }
    _running = true;
    _runningTarget = target;
    _notify();

    MasterSyncResult result;
    try {
      result = await _runTarget(target);
    } catch (e) {
      debugPrint('[MasterSync] $target failed: $e');
      result = MasterSyncResult(youtubeAdded: 0, telegramAdded: 0, error: '$e');
    }

    _lastTargetResults[target] = result;
    _lastTargetRuns[target] = DateTime.now();
    // The automatic switch keeps its own headline numbers: mixing a button's
    // result into "last pass queued …" would make the ON/OFF card claim
    // credit for work it did not do.
    _running = false;
    _runningTarget = null;
    _notify();
    // The queue just grew (or did not), so the pending/uploaded figures on
    // the Home page are already stale — recount now rather than waiting for
    // the 15-minute tick. Fire-and-forget: counting has its own guard.
    unawaited(refreshCounts());
    return result;
  }

  Future<MasterSyncResult> _runTarget(SyncTarget target) async {
    final permission = await PhotoManager.requestPermissionExtend();
    if (!permission.isAuth) {
      return const MasterSyncResult(
        youtubeAdded: 0,
        telegramAdded: 0,
        error: 'Photo library access is needed to sync',
      );
    }

    final destination = destinationFor(target);
    // Coverage reads the media index below; make sure it is on disk-loaded
    // before the first answer, or a fresh launch would scan as if nothing
    // had ever been uploaded.
    await MediaIndex.instance.ensureLoaded();
    final scan = await _collect(
      type: requestTypeFor(target),
      matches: (asset) => assetMatches(target, asset.type),
      covered: _coveredIds(destination),
    );

    if (scan.assets.isEmpty) {
      return MasterSyncResult(
        youtubeAdded: 0,
        telegramAdded: 0,
        skipped: scan.covered,
      );
    }

    // The YouTube queue only ever holds [UploadScheduler.youtubeSyncQueueCap]
    // not-yet-uploaded jobs (see [_youtubeRoom]). The scan is oldest-first,
    // so slicing to the room left hands the oldest clips to the queue and
    // reports the rest as held back — never dropped, and never un-queued:
    // the next pass tops back up to the cap as days are spent.
    var toQueue = scan.assets;
    var heldBack = 0;
    if (destination == UploadDestination.youtube) {
      final room = _youtubeRoom();
      if (room <= 0) {
        return MasterSyncResult(
          youtubeAdded: 0,
          telegramAdded: 0,
          // Everything the scan found counted as skipped: the covered ones
          // because they are already up, the rest because the cap refused
          // them for now.
          skipped: scan.covered + scan.assets.length,
          heldBack: scan.assets.length,
        );
      }
      if (toQueue.length > room) {
        heldBack = toQueue.length - room;
        toQueue = toQueue.sublist(0, room);
      }
    }

    final rows = _rows(toQueue, _titlesFor(toQueue));
    final added = await scheduler.addJobs(
      rows,
      accounts.selectedChannelId,
      accounts.currentAccount?.email ?? '',
      destination: destination,
    );

    return MasterSyncResult(
      youtubeAdded:
          destination == UploadDestination.youtube ? added.length : 0,
      telegramAdded:
          destination == UploadDestination.telegram ? added.length : 0,
      // Anything the scan passed but the queue refused had gone stale
      // mid-walk — queued by a tap, or uploaded while we were scanning.
      // Held-back assets belong in there too: they were found and not
      // added, for a different reason the row explains separately.
      skipped: scan.covered + (rows.length - added.length) + heldBack,
      heldBack: heldBack,
    );
  }

  // ------------------------------------------------------- automatic switch

  /// Scans the gallery and queues everything that has not been sent yet.
  ///
  /// Safe to call at any time: a pass that is already running is dropped, and
  /// turning the switch off mid-pass stops anything from being queued.
  Future<MasterSyncResult> syncNow() async {
    if (_running) {
      return const MasterSyncResult(youtubeAdded: 0, telegramAdded: 0);
    }
    _running = true;
    _runningTarget = null;
    _notify();
    try {
      final permission = await PhotoManager.requestPermissionExtend();
      if (!permission.isAuth) {
        return _finish(const MasterSyncResult(
          youtubeAdded: 0,
          telegramAdded: 0,
          error: 'Photo library access is needed to sync',
        ));
      }
      if (!_enabled) {
        return _finish(const MasterSyncResult(
          youtubeAdded: 0,
          telegramAdded: 0,
          error: 'Master sync was turned off',
        ));
      }

      // Each category has its own switch, so a pass only scans and queues
      // for the ones that are on — no gallery walk for photos nobody wants
      // queued, and no jobs for a destination the user turned off.
      final wantYoutube = targetEnabled(SyncTarget.youtubeVideos);
      final wantTgVideos = targetEnabled(SyncTarget.telegramVideos);
      final wantTgPhotos = targetEnabled(SyncTarget.telegramPhotos);
      final wantTgFiles = targetEnabled(SyncTarget.telegramFiles);
      if (!wantYoutube && !wantTgVideos && !wantTgPhotos && !wantTgFiles) {
        return _finish(const MasterSyncResult(
          youtubeAdded: 0,
          telegramAdded: 0,
          error: 'Every category sync is turned off',
        ));
      }

      // Both coverage sets read the media index (already-uploaded files
      // stay covered even when the queue has been cleared), so load it
      // before the first scan.
      await MediaIndex.instance.ensureLoaded();
      final ytCovered = _coveredIds(UploadDestination.youtube);
      final tgCovered = _coveredIds(UploadDestination.telegram);

      final ytAssets = <AssetEntity>[];
      final tgAssets = <AssetEntity>[];
      var skipped = 0;

      if (wantYoutube || wantTgVideos) {
        // A video covered on one side still needs the other, so the scan only
        // skips the ones that need neither.
        final bothCovered = ytCovered.where(tgCovered.contains).toSet();
        final videos = await _collect(
          type: RequestType.video,
          matches: (asset) => asset.type == AssetType.video,
          covered: bothCovered,
        );
        if (!_enabled) {
          return _finish(const MasterSyncResult(
            youtubeAdded: 0,
            telegramAdded: 0,
            error: 'Master sync was turned off',
          ));
        }
        skipped += videos.covered;
        for (final asset in videos.assets) {
          final plan = planFor(
            isVideo: true,
            hasYoutubeJob: ytCovered.contains(asset.id),
            hasTelegramJob: tgCovered.contains(asset.id),
          );
          if (wantYoutube && plan.youtube) ytAssets.add(asset);
          if (wantTgVideos && plan.telegram) tgAssets.add(asset);
        }
      }

      if (wantTgPhotos) {
        final photos = await _collect(
          type: RequestType.image,
          matches: (asset) => asset.type == AssetType.image,
          covered: tgCovered,
        );
        if (!_enabled) {
          return _finish(const MasterSyncResult(
            youtubeAdded: 0,
            telegramAdded: 0,
            error: 'Master sync was turned off',
          ));
        }
        skipped += photos.covered;
        tgAssets.addAll(photos.assets);
      }

      if (wantTgFiles) {
        final files = await _collect(
          type: RequestType.all,
          matches: (asset) =>
              asset.type == AssetType.audio || asset.type == AssetType.other,
          covered: tgCovered,
        );
        if (!_enabled) {
          return _finish(const MasterSyncResult(
            youtubeAdded: 0,
            telegramAdded: 0,
            error: 'Master sync was turned off',
          ));
        }
        skipped += files.covered;
        tgAssets.addAll(files.assets);
      }

      // One destination means one chronological queue, and photos and files
      // were scanned separately from the videos they are mixed in with.
      tgAssets.sort((a, b) => a.createDateTime.compareTo(b.createDateTime));

      // Same 5-day ceiling as the per-category path — see [_youtubeRoom].
      // Without this the master switch would be the one hole in the cap: it
      // scans the whole library and would happily schedule a decade of clips
      // onto YouTube's next days. The scan is already oldest-first, so
      // trimming keeps the oldest clips for the queue and holds the rest
      // back for the next pass (they are never dropped, and never un-queued).
      var heldBack = 0;
      if (ytAssets.isNotEmpty) {
        final room = _youtubeRoom();
        if (room <= 0) {
          heldBack = ytAssets.length;
          ytAssets.clear();
        } else if (ytAssets.length > room) {
          heldBack = ytAssets.length - room;
          ytAssets.removeRange(room, ytAssets.length);
        }
      }

      if (ytAssets.isEmpty && tgAssets.isEmpty) {
        return _finish(MasterSyncResult(
          youtubeAdded: 0,
          telegramAdded: 0,
          skipped: skipped + heldBack,
          heldBack: heldBack,
        ));
      }

      // Titles are resolved once for every asset in the pass, so the same
      // video queued to both destinations leaves with the same title on both
      // rows — the YouTube page maps uploads back to local assets by title
      // when it has no video id, and two different titles would resolve to
      // the wrong clip.
      final titles = _titlesFor({...ytAssets, ...tgAssets});

      final channelId = accounts.selectedChannelId;
      final email = accounts.currentAccount?.email ?? '';

      // Telegram first: those jobs go straight to pending, while the
      // YouTube call reads today's occupancy to decide what still fits and
      // what rolls onto the next days. The counts come back from addJobs
      // itself — anything it refused as already queued or already uploaded
      // was never added, however many rows the scan handed over.
      var ytAdded = 0;
      var tgAdded = 0;
      if (tgAssets.isNotEmpty) {
        tgAdded = (await scheduler.addJobs(_rows(tgAssets, titles), channelId,
                email,
                destination: UploadDestination.telegram))
            .length;
      }
      if (ytAssets.isNotEmpty) {
        ytAdded = (await scheduler.addJobs(_rows(ytAssets, titles), channelId,
                email,
                destination: UploadDestination.youtube))
            .length;
      }

      return _finish(MasterSyncResult(
        youtubeAdded: ytAdded,
        telegramAdded: tgAdded,
        skipped: skipped +
            (ytAssets.length - ytAdded) +
            (tgAssets.length - tgAdded) +
            heldBack,
        heldBack: heldBack,
      ));
    } catch (e) {
      debugPrint('[MasterSync] sync failed: $e');
      return _finish(MasterSyncResult(
        youtubeAdded: 0,
        telegramAdded: 0,
        error: '$e',
      ));
    } finally {
      _running = false;
      _runningTarget = null;
      _notify();
    }
  }

  MasterSyncResult _finish(MasterSyncResult result) {
    _lastRun = DateTime.now();
    _lastYoutube = result.youtubeAdded;
    _lastTelegram = result.telegramAdded;
    _lastError = result.error;
    return result;
  }

  // ------------------------------------------------------------- scanning

  /// Every asset of [type] that [matches] and is not in [covered], oldest
  /// first — the whole remainder, not a slice of it.
  ///
  /// Oldest first is the point of a sync: the queue hands its work to the
  /// uploader in list order, so the oldest waiting clip goes up first.
  ///
  /// Coverage is checked **while paging**, not afterwards — otherwise the
  /// walk would be spent on assets that need no work, and a phone with ten
  /// years of already uploaded videos would never reach the handful still
  /// waiting. Because it is checked per asset, pressing a category's toggle
  /// off and on again queues exactly what is left over: the files already
  /// sitting in the queue are covered, so they are counted as "already
  /// uploaded" here and never handed to the scheduler a second time.
  ///
  /// The walk prefers the library's *everything* album when there is one —
  /// every other album is a subset of it, so walking them all would look at
  /// the same photo once per album it appears in and only ever add work.
  Future<ScanResult> _collect({
    required RequestType type,
    required bool Function(AssetEntity asset) matches,
    required Set<String> covered,
  }) async {
    final albums = await PhotoManager.getAssetPathList(type: type);
    final everything = [for (final a in albums) if (a.isAll) a];
    final walk = everything.isNotEmpty ? everything : albums;

    final picked = <String, AssetEntity>{};
    // A set rather than a counter: the same asset can be reached twice on a
    // library with no "everything" album, and counting it twice would make
    // the status line claim more was already up than really is.
    final seenCovered = <String>{};

    for (final album in walk) {
      var page = 0;
      while (true) {
        final batch = await album.getAssetListPaged(page: page, size: 500);
        if (batch.isEmpty) break;
        for (final asset in batch) {
          if (!matches(asset)) continue;
          if (covered.contains(asset.id)) {
            seenCovered.add(asset.id);
            continue;
          }
          picked[asset.id] = asset;
        }
        if (batch.length < 500) break;
        page++;
      }
    }

    final assets = picked.values.toList()
      ..sort((a, b) => a.createDateTime.compareTo(b.createDateTime));
    return (assets: assets, covered: seenCovered.length);
  }

  /// One title per asset, keyed by id, seeded with every title already in
  /// the queue so a new row can never collide with an existing one.
  Map<String, String> _titlesFor(Iterable<AssetEntity> assets) {
    final fmt = DateFormat('dd MMMM yyyy HH:mm');
    final used = <String>{for (final j in scheduler.jobs) j.title.trim()};
    final titles = <String, String>{};
    for (final asset in assets) {
      titles[asset.id] = _uniqueTitle(fmt, used, asset.createDateTime);
    }
    return titles;
  }

  List<Map<String, String>> _rows(
    List<AssetEntity> assets,
    Map<String, String> titles,
  ) =>
      [
        for (final asset in assets)
          {'assetId': asset.id, 'title': titles[asset.id]!},
      ];

  /// Two clips captured in the same minute must not leave the queue with
  /// identical titles — the YouTube page maps uploads back to local assets by
  /// title when it has no video id, and a tie would resolve to the wrong
  /// one.
  String _uniqueTitle(
    DateFormat fmt,
    Set<String> used,
    DateTime created,
  ) {
    final base = fmt.format(created);
    var title = base;
    var n = 2;
    while (used.contains(title)) {
      title = '$base #$n';
      n++;
    }
    used.add(title);
    return title;
  }
}
