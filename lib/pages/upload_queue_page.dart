import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:intl/intl.dart';
import 'package:fluttertoast/fluttertoast.dart';

import '../youtube_uploader.dart';
import '../services/upload_cancel.dart';
import '../services/upload_scheduler.dart';
import '../services/media_cache.dart';
import '../services/media_index.dart';
import '../services/account_manager.dart';
import '../services/telegram_service.dart';
import '../services/youtube_sync.dart';
import '../services/folder_store.dart';
import '../services/photos_sync_controller.dart';
import '../services/photos_sync_store.dart';
import '../services/shared_album_uploader.dart';
import 'folder_strip.dart';
import 'photos_sync_card.dart';
import 'local_photo_viewer.dart';
import 'phone_data_bar_buttons.dart';
import 'reel_player_page.dart';

class UploadQueuePage extends StatefulWidget {
  final UploadScheduler scheduler;
  final AccountManager accountManager;
  final String? accessToken;
  final TelegramService? telegramService;
  final FolderStore? folderStore;

  /// The iCloud Shared Albums Sync controller, when the shell has one.
  ///
  /// Optional (and never rendered by the sentinel copy) so this page keeps
  /// working exactly as before in tests or when the feature is absent. The
  /// card it feeds only *reports* on the queue — jobs, statuses and retries
  /// all still come from [scheduler].
  final PhotosSyncController? photosSync;

  /// The infinite-scroll loop mounts a second copy of this page as its end
  /// sentinel. That copy shares the scheduler but must never claim jobs —
  /// otherwise both copies run an upload at once over one Telegram socket.
  final bool isSentinel;

  /// Whether this copy is the page actually on screen.
  ///
  /// The shell mounts every PageView neighbor within scroll-cache range, so
  /// merely being built is not a signal to start loading: the first gallery
  /// walk and the first badge/destination checks wait for this to flip true.
  /// Uploads are deliberately *not* gated on it — the runner, the heartbeat
  /// and the scheduler listener attach in [initState] regardless, so the
  /// queue keeps pumping while this page sits behind Home.
  final bool active;

  const UploadQueuePage({
    Key? key,
    required this.scheduler,
    required this.accountManager,
    this.accessToken,
    this.telegramService,
    this.folderStore,
    this.photosSync,
    this.isSentinel = false,
    this.active = true,
  }) : super(key: key);

  @override
  State<UploadQueuePage> createState() => _UploadQueuePageState();
}

class _UploadQueuePageState extends State<UploadQueuePage>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  @override
  bool get wantKeepAlive => true;
  /// Uploads in flight are counted by `UploadScheduler` (see its `pump`),
  /// not here: this State can be rebuilt, kept alive or never opened, and
  /// none of that may stall the queue or let two copies of the page claim
  /// work at once. This page only supplies the runner.
  bool _isDisposed = false;
  List<AssetEntity> _galleryVideos = [];
  Set<AssetEntity> _selectedForQueue = {};
  bool _showPicker = true;
  final ScrollController _scrollCtrl = ScrollController();
  final ScrollController _queueScrollCtrl = ScrollController();
  ValueNotifier<String?> _headerDateNotifier = ValueNotifier(null);
  int _localTabIndex = 0;

  /// The Local page sits inside a `PageView`, so its element can be rebuilt
  /// from scratch whenever the shell refreshes — and then the grid comes back
  /// at the top even though the user had scrolled halfway down. These live
  /// outside the State so the new element can pick the position back up.
  /// Only the real page (never the infinite-scroll sentinel) records state.
  static double _savedGridOffset = 0;
  static double _savedQueueOffset = 0;
  static int _savedTabIndex = 0;
  static bool _savedShowPicker = true;

  /// Which page of the **Waiting** backlog is on screen — the section that
  /// grows into the thousands, so the one that needs paging at all. Static
  /// for the same reason as the scroll offsets: the shell rebuilds this page
  /// from scratch whenever it refreshes, and a fresh element must not dump
  /// the user back to page 1 of a 150-page backlog.
  static int _savedQueuePage = 0;

  /// Jobs per queue page. One tile is a whole row with badges and progress,
  /// so past a couple of dozen the list stops being scannable anyway — and a
  /// bounded page keeps the eagerly-built `ListView` cheap.
  static const int _queuePageSize = 20;

  /// The Waiting section's own page index.
  int _queuePage = 0;

  /// Which day the "Scheduled · YouTube" card is showing. Static for the
  /// same reason as [_savedQueuePage]: the shell rebuilds this page from
  /// scratch whenever it refreshes, and a fresh element must not throw the
  /// user back to the first day of a plan that runs for five.
  static int _savedYtScheduleDay = 0;

  int _ytScheduleDay = 0;

  /// Which page of the completed history is on screen. Separate from
  /// [_queuePage] because it is a separate list with its own length —
  /// sharing one index would make one pager silently clamp the other.
  static int _savedCompletedPage = 0;

  int _completedPage = 0;

  /// The other two sections page on their own index for the same reason:
  /// one shared index meant one control moved four different lists, and
  /// whichever section the index happened to belong to last was the only
  /// one you could actually read.
  static int _savedScheduledPage = 0;
  static int _savedFailedPage = 0;

  int _scheduledPage = 0;
  int _failedPage = 0;

  /// Anchors for scrolling a section into view when its pager is used, so
  /// the rows the new page selected are the ones under the thumb rather
  /// than a screenful of stats card above them.
  final GlobalKey _waitingKey = GlobalKey();
  final GlobalKey _scheduledKey = GlobalKey();
  final GlobalKey _completedKey = GlobalKey();
  final GlobalKey _failedKey = GlobalKey();

  bool _gridRestored = false;
  bool _queueRestored = false;

  /// Whether the first expensive pass — gallery walk plus the post-frame
  /// badge/destination checks — has run.
  ///
  /// It waits for [UploadQueuePage.active]: the shell builds every
  /// PageView neighbor within scroll-cache range, so construction alone
  /// used to be enough to start a full photo-library walk, and the
  /// sentinel copy repeated that walk while the user sat on Home.
  bool _activated = false;

  /// Whether a gallery walk is already in flight. First activation and
  /// both "open the library" buttons can ask for one; concurrent runs
  /// used to stack full walks of the photo library on top of each other.
  bool _loadingGallery = false;

  /// Heartbeat for rolling the upload schedule forward and refreshing the
  /// YT/TG badges while the page is alive.
  Timer? _tick;

  /// Folder the picker grid is filtered to, or `null` for everything.
  String? _selectedFolderId;

  @override
  void initState() {
    super.initState();
    if (!widget.isSentinel) {
      _localTabIndex = _savedTabIndex;
      _showPicker = _savedShowPicker;
      _queuePage = _savedQueuePage;
      _ytScheduleDay = _savedYtScheduleDay;
      _completedPage = _savedCompletedPage;
      _scheduledPage = _savedScheduledPage;
      _failedPage = _savedFailedPage;
    }
    WidgetsBinding.instance.addObserver(this);
    // The sentinel copy is a swipe placeholder: it shares the scheduler's
    // state for the frame or two it may be on screen, but it must not add
    // its own listeners — every notification would rebuild a page nobody
    // is looking at, on top of the real copy doing the same.
    if (!widget.isSentinel) {
      widget.scheduler.addListener(_onSchedulerChanged);
      widget.telegramService?.addListener(_onTelegramChanged);
      widget.folderStore?.addListener(_onFoldersChanged);
    }
    _scrollCtrl.addListener(_onGridScrolled);
    _queueScrollCtrl.addListener(_onQueueScrolled);
    // Hand the scheduler its runner: from here on it decides how many jobs
    // run and which one is next, and starts them the moment there is room.
    if (!widget.isSentinel) widget.scheduler.attachRunner(_runUpload);
    if (!widget.isSentinel) {
      _tick = Timer.periodic(const Duration(seconds: 60), (_) => _onTick());
    }
    _restoreScrollPosition();
    if (widget.active) _activate();
  }

  @override
  void didUpdateWidget(covariant UploadQueuePage old) {
    super.didUpdateWidget(old);
    // The shell rebuilds every page on each scheduler notification; only a
    // real false→true transition may start the deferred first load.
    if (widget.active && !old.active) _activate();
  }

  /// The one expensive first pass, run the first time this copy is really
  /// on screen. Everything here used to run in [initState], which meant it
  /// ran for every constructed copy — including the sentinel and the
  /// neighbors the PageView keeps within scroll-cache range while the user
  /// is resting on a completely different tab.
  void _activate() {
    if (_activated || widget.isSentinel) return;
    _activated = true;
    _loadGallery();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _updateCurrentMonth();
      // Deleting a copy in the official Telegram app is invisible to us
      // until something asks Telegram about it — do that once the page is
      // up rather than waiting for the user to visit the Telegram tab.
      _requestBadgeCheck();
      _refreshDefaultDestination();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    _requestBadgeCheck();
    // Coming back from the background is exactly when the keychain was
    // least able to answer (device locked, launch in the background), so it
    // is the most likely moment for the read to have failed on first try.
    _retryStorageIfNeeded();
  }

  /// Re-attempts the storage read while it is failing, from every place the
  /// page wakes up. A blocked read means the queue is being shown empty and
  /// every save is refused — waiting for the user to notice a banner and tap
  /// it would leave the app one crash away from losing the queue for good.
  Future<void> _retryStorageIfNeeded() async {
    if (widget.isSentinel) return;
    final blocked = widget.scheduler.writesBlocked ||
        MediaIndex.instance.writesBlocked;
    if (!blocked) return;
    try {
      await widget.scheduler.retryStorageRead();
    } catch (_) {
      // A failed retry just leaves the banner up; the next heartbeat tries.
    }
    try {
      await MediaIndex.instance.retryStorageRead();
    } catch (_) {
      // Same: keep the banner rather than crash the page.
    }
    if (mounted) setState(() {});
  }

  /// One heartbeat while the page is alive. Scheduling only used to move
  /// forward on a restart, so a queue left open across midnight would sit on
  /// yesterday's date forever; the badge check rides along because deleted
  /// copies on YouTube or Telegram are invisible until something asks.
  void _onTick() {
    if (!mounted || widget.isSentinel) return;
    widget.scheduler.promoteDueScheduled();
    // Re-evaluate the funnel every minute, not just when the queue changes.
    // claimNext() refuses YouTube once today's 15 are spent, and nothing else
    // fires at midnight — so this tick is what lets a job that was blocked
    // yesterday get claimed after the budget resets.
    _processNextIfNeeded();
    _requestBadgeCheck();
    // The drawer can flip the default destination while this page is behind
    // it; the queue button's count is derived from it, so keep it current.
    _refreshDefaultDestination();
    // Keep trying a failed storage read on the heartbeat too: a keychain
    // that was locked at launch usually answers a minute later.
    _retryStorageIfNeeded();
    // And take back the copies photo_manager has exported into tmp since the
    // last pass. An overnight run creates one per upload; leaving them all
    // for iOS to reclaim is what filled the container to 2 GB and made the
    // reclamation land in the middle of uploads.
    unawaited(MediaCache.instance.sweep());
  }

  /// The long-press path for a multi-selection: one sheet files every picked
  /// tile at once, instead of dragging them onto chips one by one.
  Future<void> _moveSelectionToFolder() async {
    final store = widget.folderStore;
    if (store == null || _selectedForQueue.isEmpty) return;
    await showMoveToFolderSheet(
      context,
      store: store,
      scope: FolderScope.local,
      itemIds: [for (final a in _selectedForQueue) a.id],
      currentFolderId: _selectedFolderId,
    );
  }

  void _onFoldersChanged() {
    if (_isDisposed) return;
    if (_selectedFolderId != null &&
        widget.folderStore?.byId(_selectedFolderId) == null) {
      _selectedFolderId = null;
    }
    setState(() {});
  }

  @override
  void dispose() {
    _isDisposed = true;
    _tick?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    // Only detach our own runner — the sentinel shares the scheduler and must
    // never take the real page's funnel away from it.
    if (!widget.isSentinel) widget.scheduler.detachRunner(_runUpload);
    widget.scheduler.removeListener(_onSchedulerChanged);
    widget.telegramService?.removeListener(_onTelegramChanged);
    widget.folderStore?.removeListener(_onFoldersChanged);
    _scrollCtrl.removeListener(_onGridScrolled);
    _queueScrollCtrl.removeListener(_onQueueScrolled);
    _scrollCtrl.dispose();
    _queueScrollCtrl.dispose();
    _headerDateNotifier.dispose();
    super.dispose();
  }

  void _onGridScrolled() {
    _updateCurrentMonth();
    if (widget.isSentinel || !_scrollCtrl.hasClients) return;
    _savedGridOffset = _scrollCtrl.offset;
  }

  void _onQueueScrolled() {
    if (widget.isSentinel || !_queueScrollCtrl.hasClients) return;
    _savedQueueOffset = _queueScrollCtrl.offset;
  }

  /// Puts the user back where they were, but only once the list it applies to
  /// actually exists — jumping any earlier would clamp against a zero extent
  /// and immediately lose the position again.
  void _restoreScrollPosition() {
    if (widget.isSentinel || !mounted) return;
    // Only bother for the list that is actually on screen; a controller with
    // no clients would silently swallow the jump and mark it as done.
    final needGrid = !_gridRestored && _showPicker;
    final needQueue = !_queueRestored && !_showPicker;
    if (!needGrid && !needQueue) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.isSentinel) return;

      if (!_gridRestored &&
          _showPicker &&
          _scrollCtrl.hasClients &&
          _galleryVideos.isNotEmpty) {
        _gridRestored = true;
        final target = _savedGridOffset;
        final max = _scrollCtrl.position.maxScrollExtent;
        if (target > 0 && max > 0) {
          _scrollCtrl.jumpTo(target > max ? max : target);
        }
      }

      if (!_queueRestored && !_showPicker && _queueScrollCtrl.hasClients) {
        _queueRestored = true;
        final target = _savedQueueOffset;
        final max = _queueScrollCtrl.position.maxScrollExtent;
        if (target > 0 && max > 0) {
          _queueScrollCtrl.jumpTo(target > max ? max : target);
        }
      }
    });
  }

  /// Switching between the gallery grid and the queue list tears down the
  /// list that is going away, so its counterpart has to be re-restored when
  /// it comes back instead of staying marked as done.
  void _setShowPicker(bool value) {
    if (!widget.isSentinel) _savedShowPicker = value;
    if (value) _refreshDefaultDestination();
    setState(() => _showPicker = value);
    _gridRestored = false;
    _queueRestored = false;
    _restoreScrollPosition();
  }

  void _setLocalTabIndex(int index) {
    if (!widget.isSentinel) _savedTabIndex = index;
    // An empty tab replaces the grid with a spinner, which drops the
    // position — so the next grid build has to put it back.
    _gridRestored = false;
    setState(() => _localTabIndex = index);
    _restoreScrollPosition();
  }

  /// Moves the Waiting backlog to another page.
  void _gotoQueuePage(int page) {
    if (page == _queuePage) return;
    _queuePage = page;
    if (!widget.isSentinel) _savedQueuePage = page;
    setState(() {});
    _scrollToSection(_waitingKey);
  }

  /// Moves the Scheduled section to another page.
  void _gotoScheduledPage(int page) {
    if (page == _scheduledPage) return;
    _scheduledPage = page;
    if (!widget.isSentinel) _savedScheduledPage = page;
    setState(() {});
    _scrollToSection(_scheduledKey);
  }

  /// Moves the Failed section to another page.
  void _gotoFailedPage(int page) {
    if (page == _failedPage) return;
    _failedPage = page;
    if (!widget.isSentinel) _savedFailedPage = page;
    setState(() {});
    _scrollToSection(_failedKey);
  }

  /// Puts [anchor] just under the app bar once the new page is on screen.
  ///
  /// Every pager lives in its header now, so a tap has to leave *that*
  /// section's rows in view: the old control jumped to the top of the list,
  /// which meant paging the history landed you on the stats card with the
  /// rows you asked for still a screen below.
  void _scrollToSection(GlobalKey anchor) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || anchor.currentContext == null) return;
      if (!_queueScrollCtrl.hasClients) return;
      // The list is drawn behind a transparent app bar (extendBodyBehind-
      // AppBar), so "top of the viewport" is underneath it — align to the
      // fraction of the viewport that sits below the bar instead.
      final position = _queueScrollCtrl.position;
      final inset = MediaQuery.of(context).padding.top +
          kToolbarHeight +
          12;
      final alignment =
          (inset / position.viewportDimension).clamp(0.0, 1.0);
      Scrollable.ensureVisible(
        anchor.currentContext!,
        alignment: alignment,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    });
  }

  /// The Telegram page re-syncs history whenever it loads or refreshes, and
  /// coming back to the app is the other moment deletions happen. Both must
  /// re-check uploads against Telegram so the Local TG badge reflects what is
  /// really still there instead of what was true when the job completed.
  int _lastCheckedSyncGeneration = -1;
  bool _verifyingBadges = false;
  bool _tgRestoreAttempted = false;
  DateTime _lastBadgeCheck = DateTime.fromMillisecondsSinceEpoch(0);

  void _onTelegramChanged() {
    if (!mounted) return;
    setState(() {});
    final tel = widget.telegramService;
    if (tel == null || widget.isSentinel) return;
    // Only a fresh history sync carries new facts; other notifications
    // (connect, thumbnail cache) must not turn into network traffic.
    if (tel.syncGeneration != _lastCheckedSyncGeneration) {
      _requestBadgeCheck(force: true);
    }
  }

  /// [force] bypasses the cooldown, used when something actually changed.
  void _requestBadgeCheck({bool force = false}) {
    if (!mounted || widget.isSentinel) return;
    if (!force &&
        DateTime.now().difference(_lastBadgeCheck) <
            const Duration(seconds: 15)) {
      return;
    }
    _lastBadgeCheck = DateTime.now();
    final tel = widget.telegramService;
    if (tel != null) _verifyTelegramBadges(tel);
    _verifyYoutubeBadges();
  }

  bool _verifyingYoutube = false;

  /// The YouTube half of the badge check: asks the channel which of the
  /// uploads still exist, so a video deleted on YouTube stops wearing the YT
  /// badge on the local grid — the same contract the Telegram check gives the
  /// TG badge.
  Future<void> _verifyYoutubeBadges() async {
    if (_verifyingYoutube || widget.isSentinel) return;
    final token = widget.accessToken;
    if (token == null || token.isEmpty) return;
    _verifyingYoutube = true;
    try {
      final jobs = widget.scheduler.jobs
          .where((j) => j.status == JobStatus.completed && j.uploadedToYoutube)
          .toList();
      if (jobs.isEmpty) return;

      final probes = [
        for (final j in jobs)
          YoutubeUploadProbe(
            key: j.id,
            videoId: j.youtubeVideoId,
            // Tagged form: the probe then searches for the UUID, which is
            // unique, instead of a date title that can collide with others.
            title: j.taggedTitle,
          ),
      ];

      final verdict = await YoutubeSync.verifyUploads(token, probes);
      // null = nothing could be verified; keep whatever we already knew
      // instead of handing every badge back.
      if (verdict == null) return;
      widget.scheduler.applyYoutubeVerdict(
        present: verdict.present,
        absent: verdict.absent,
      );
    } catch (e) {
      debugPrint('YouTube badge check failed: $e');
    } finally {
      _verifyingYoutube = false;
    }
  }

  Future<void> _verifyTelegramBadges(TelegramService tel) async {
    if (_verifyingBadges) return;
    _verifyingBadges = true;
    try {
      // The Telegram page is what usually restores the session, but the Local
      // page has to be able to verify on its own — otherwise the badge can
      // only ever clear after the user has visited that other tab.
      if (!tel.isAuthenticated && !_tgRestoreAttempted) {
        _tgRestoreAttempted = true;
        try {
          await tel.tryRestoreSession();
        } catch (e) {
          debugPrint('Telegram badge check: session restore failed: $e');
        }
      }
      if (!tel.isAuthenticated) return;

      final jobs = widget.scheduler.jobs
          .where((j) => j.status == JobStatus.completed && j.uploadedToTelegram)
          .toList();
      if (jobs.isEmpty) return;

      final probes = [
        for (final j in jobs)
          TelegramUploadProbe(
            key: j.id,
            messageId: int.tryParse(j.telegramMessageId ?? ''),
            title: j.taggedTitle,
          ),
      ];

      final verdict = await tel.verifyUploads(probes);
      // null = nothing could be verified; keep whatever we already knew
      // instead of handing every badge back.
      if (verdict == null) return;
      _lastCheckedSyncGeneration = tel.syncGeneration;
      widget.scheduler.applyTelegramVerdict(
        present: verdict.present,
        absent: verdict.absent,
      );
    } catch (e) {
      debugPrint('Telegram badge check failed: $e');
    } finally {
      _verifyingBadges = false;
    }
  }

  void _onSchedulerChanged() {
    if (!mounted) return;
    setState(() {});
    // Deferred: scheduler notifications fire synchronously from inside
    // claimNext()/markFailed(), which used to re-enter _processNextIfNeeded()
    // before the slot was counted and start every pending job at once.
    scheduleMicrotask(() {
      if (mounted) _processNextIfNeeded();
    });
  }

  Future<void> _loadGallery() async {
    if (_loadingGallery) return;
    _loadingGallery = true;
    try {
      await _walkGallery();
    } finally {
      _loadingGallery = false;
    }
  }

  /// The actual photo-library walk behind [_loadGallery].
  ///
  /// Permission, then one paged pass per media type — the single most
  /// expensive thing this page does, and the reason both copies of it
  /// loading at once was worth a guard of its own.
  Future<void> _walkGallery() async {
    final permission = await PhotoManager.requestPermissionExtend();
    if (!permission.isAuth) return;
    List<AssetEntity> all = [];
    for (final type in [RequestType.image, RequestType.video, RequestType.audio]) {
      final albums = await PhotoManager.getAssetPathList(type: type);
      for (final album in albums) {
        all.addAll(await album.getAssetListPaged(page: 0, size: 500));
      }
    }
    if (mounted) {
      final videos = {for (final v in all) v.id: v}.values.toList();
      videos.sort((a, b) => b.createDateTime.compareTo(a.createDateTime));
      setState(() {
        _galleryVideos = videos;
        _thumbnailCache.clear();
      });
      WidgetsBinding.instance.addPostFrameCallback((_) => _updateCurrentMonth());
      _restoreScrollPosition();
      _requestBadgeCheck();
    }
    _processNextIfNeeded();
  }

  /// Cached so the "Add N to Queue" count can mirror the routing
  /// [_handleAddToQueue] will run without awaiting secure storage inside
  /// build. Refreshed whenever that routing actually reads it.
  UploadDestination _defaultDest = UploadDestination.youtube;

  Future<UploadDestination> _readDefaultDestination() async {
    _defaultDest = await TelegramService.getDefaultDestination();
    return _defaultDest;
  }

  /// Re-reads the stored default and rebuilds only when it actually moved —
  /// the drawer can change it while this page sits behind it.
  Future<void> _refreshDefaultDestination() async {
    final dest = await TelegramService.getDefaultDestination();
    if (!mounted || dest == _defaultDest) return;
    setState(() => _defaultDest = dest);
  }

  /// Whether [job] counts as work for [dest]'s side of the upload. Jobs are
  /// created per destination, but a legacy `both` job covers both.
  static bool _jobCovers(UploadJob job, UploadDestination dest) =>
      job.destination == dest || job.destination == UploadDestination.both;

  /// Whether the copy [job] stands for is still believed to be on [dest].
  /// A completed job whose copy has since been deleted (the badge is cleared
  /// by the verification pass) must never block re-uploading that video.
  bool _jobStillThere(UploadJob job, UploadDestination dest) =>
      dest == UploadDestination.telegram
          ? widget.scheduler.isOnTelegram(job)
          : widget.scheduler.isOnYoutube(job);

  /// Whether [v] can still get a new job for [dest]: nothing in flight on
  /// that side, and either no finished upload there or one whose copy is
  /// gone. Everything about "why didn't my selection upload" comes back to
  /// this predicate, so it is per destination — a video already queued for
  /// Telegram is still fair game for YouTube, and a video deleted from
  /// Telegram is fair game for Telegram again.
  bool _canQueue(AssetEntity v, UploadDestination dest) {
    if (dest == UploadDestination.telegram &&
        widget.telegramService == null) {
      return false;
    }
    // YouTube ingests video only; stills and audio would just fail.
    if (dest == UploadDestination.youtube && v.type != AssetType.video) {
      return false;
    }
    for (final j in widget.scheduler.jobs) {
      if (j.assetId != v.id || !_jobCovers(j, dest)) continue;
      if (j.status != JobStatus.completed) return false;
      if (_jobStillThere(j, dest)) return false;
    }
    return true;
  }

  /// How many of [assets] would really get a job from the routing
  /// [_handleAddToQueue] performs for the current default destination. The
  /// button label has to agree with what happens, or the user counts the
  /// tiles and gets a different number of uploads.
  int _addToQueueCount(Iterable<AssetEntity> assets) {
    if (widget.telegramService == null) {
      return assets.where((v) => _canQueue(v, UploadDestination.youtube)).length;
    }
    switch (_defaultDest) {
      case UploadDestination.telegram:
        return assets
            .where((v) => _canQueue(v, UploadDestination.telegram))
            .length;
      case UploadDestination.youtube:
        // Still files cannot go to YouTube, so that case falls through to
        // the destination dialog whose only live option is Telegram.
        if (assets.any((v) => v.type != AssetType.video)) {
          return assets
              .where((v) => _canQueue(v, UploadDestination.telegram))
              .length;
        }
        return assets
            .where((v) => _canQueue(v, UploadDestination.youtube))
            .length;
      case UploadDestination.both:
        return assets
            .where((v) =>
                _canQueue(v, UploadDestination.youtube) ||
                _canQueue(v, UploadDestination.telegram))
            .length;
      case UploadDestination.sharedAlbum:
        // The default-destination picker only ever offers YouTube, Telegram
        // or both, so a photos destination cannot be the default. Nothing
        // from the gallery picker routes here.
        return 0;
    }
  }

  /// Queues [assets] once per entry in [destinations] — separately, because
  /// coverage is per destination and a Telegram job must not disqualify the
  /// same video from going to YouTube.
  ///
  /// Returns how many distinct assets received at least one job.
  Future<int> _addAssetsToQueue(
    List<AssetEntity> assets, {
    required List<UploadDestination> destinations,
    String? folder,
    bool clearSelection = false,
  }) async {
    if (assets.isEmpty || destinations.isEmpty) return 0;

    final channelId = widget.accountManager.selectedChannelId;
    final email = widget.accountManager.currentAccount?.email ?? '';
    final now = DateTime.now();
    final titleFmt = DateFormat('dd MMMM yyyy HH:mm');
    final queued = <String>{};

    for (final destination in destinations) {
      final targets = assets.where((v) => _canQueue(v, destination)).toList();
      if (targets.isEmpty) continue;

      final entries = <Map<String, String>>[];
      for (int i = 0; i < targets.length; i++) {
        final v = targets[i];
        // The file's *name*, never the file itself: `await v.file` makes
        // photo_manager write a full-size copy into the app's tmp for every
        // queued item (222 of them took a device to 2.13 GB), and iOS
        // reclaims tmp whenever it feels like it — which is how those same
        // copies turned into `PathNotFoundException` failures hours later.
        // The path is resolved when the upload actually runs.
        String? name;
        try {
          name = await v.titleAsync;
        } catch (_) {
          name = null;
        }
        final ts = now.add(Duration(minutes: i));
        entries.add({
          'assetId': v.id,
          'title': titleFmt.format(ts),
          if (name != null && name.isNotEmpty) 'fileName': name,
        });
      }

      final added = await widget.scheduler.addJobs(entries, channelId, email,
          destination: destination, folder: folder);
      // Only what the scheduler actually accepted: a file it refused as
      // already queued or already uploaded must not count as "added", or
      // the toast would claim work that never happened.
      queued.addAll(added);
    }

    if (clearSelection && mounted) {
      setState(() => _selectedForQueue.clear());
    }
    return queued.length;
  }

  /// The "clear whole queue" button, behind its confirmation: nothing is
  /// removed until the user says so, and the dialog spells out what is
  /// about to go — how many jobs, and how many of them are mid-flight and
  /// will be stopped. The upload history (media index) is kept, so cleared
  /// files are not invited back by the next sync.
  Future<void> _confirmClearQueue() async {
    final scheduler = widget.scheduler;
    final total = scheduler.jobs.length;
    if (total == 0) return;
    final running = scheduler.uploadingCount;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clear the whole queue?'),
        content: Text(
          running > 0
              ? '$total jobs will be removed — including $running upload(s) '
                  'in flight, which stop at their next piece. Files already '
                  'uploaded stay remembered and will not be queued again. '
                  'This cannot be undone.'
              : '$total jobs will be removed. Files already uploaded stay '
                  'remembered and will not be queued again. This cannot be '
                  'undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await scheduler.clearAll();
  }

  Future<void> _deleteSelected() async {
    if (_selectedForQueue.isEmpty) return;
    final count = _selectedForQueue.length;
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: const Text('Delete videos?',
            style: TextStyle(color: Colors.white)),
        content: Text('Move $count video$count to Trash?',
            style: TextStyle(color: Colors.grey[400])),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('Move to Trash', style: TextStyle(color: Colors.red[300])),
          ),
        ],
      ),
    );
    if (confirm != true) return;

    final ids = _selectedForQueue.map((v) => v.id).toList();
    await PhotoManager.editor.deleteWithIds(ids);
    setState(() {
      _galleryVideos.removeWhere((v) => _selectedForQueue.contains(v));
      _selectedForQueue.clear();
    });
  }

  bool _hasNonVideo(Iterable<AssetEntity> assets) =>
      assets.any((a) => a.type != AssetType.video);

  /// Routes [assets] through the app-wide default destination and queues
  /// them there. [folder], when given, tags the jobs so the upload lands in
  /// that folder on both sides (Telegram `#caption`, YouTube playlist) and
  /// the queue row shows where it came from.
  ///
  /// Returns how many assets actually received a job.
  /// [announce] is turned off by callers that show their own, more specific
  /// toast — two back-to-back toasts for one action just talk over each other.
  Future<int> _handleAddToQueue({
    required List<AssetEntity> assets,
    String? folder,
    bool clearSelection = false,
    bool announce = true,
  }) async {
    if (assets.isEmpty) return 0;
    final tel = widget.telegramService;
    if (tel == null) {
      return _addAssetsToQueue(assets,
          destinations: const [UploadDestination.youtube],
          folder: folder,
          clearSelection: clearSelection);
    }
    final defaultDest = await _readDefaultDestination();
    final mixed = _hasNonVideo(assets);

    switch (defaultDest) {
      case UploadDestination.telegram:
        final n = await _addAssetsToQueue(assets,
            destinations: const [UploadDestination.telegram],
            folder: folder,
            clearSelection: clearSelection);
        if (n > 0 && announce) {
          Fluttertoast.showToast(msg: 'Added to Telegram queue');
        }
        return n;

      case UploadDestination.both:
        // One pass, both sides. Queueing Telegram first and then reading the
        // selection again for YouTube used to find it empty — the first pass
        // had already cleared it — which is how "both" uploaded to Telegram
        // only. Coverage is per destination, so the second destination still
        // queues the same videos.
        final n = await _addAssetsToQueue(assets,
            destinations: const [
              UploadDestination.telegram,
              UploadDestination.youtube,
            ],
            folder: folder,
            clearSelection: clearSelection);
        if (n > 0 && announce) {
          Fluttertoast.showToast(msg: 'Added to YouTube + Telegram queue');
        }
        return n;

      case UploadDestination.youtube:
        if (!mixed) {
          return _addAssetsToQueue(assets,
              destinations: const [UploadDestination.youtube],
              folder: folder,
              clearSelection: clearSelection);
        }
        final dest = await _showDestinationPicker(true);
        if (dest == null) return 0;
        return _addAssetsToQueue(assets,
            destinations: [dest],
            folder: folder,
            clearSelection: clearSelection);

      case UploadDestination.sharedAlbum:
        // Photos jobs are created by the Photos sync controller through
        // `addJobs` directly; the gallery picker never sends work there.
        return 0;
    }
  }

  /// Long-press a folder chip → "Upload folder": every item in the folder is
  /// queued through the default destination (YouTube / Telegram / both),
  /// tagged with the folder name — so the Telegram copy carries the
  /// `#folder` caption, the YouTube copy lands in that playlist, and the
  /// folder itself keeps holding exactly the videos that went up.
  Future<void> _uploadFolder(MediaFolder folder) async {
    final store = widget.folderStore;
    if (store == null) return;
    final ids = store.filterIds(FolderScope.local, folder.id);
    final assets = ids == null
        ? <AssetEntity>[]
        : _galleryVideos.where((v) => ids.contains(v.id)).toList();
    if (assets.isEmpty) {
      Fluttertoast.showToast(msg: '${folder.name} has nothing to upload');
      return;
    }

    // Membership is by asset id and idempotent, so re-filing is a no-op for
    // items already dropped in and a catch-up for anything that arrived by
    // another route (move sheet, backup import).
    await store.addItems(folder.id, [for (final a in assets) a.id]);

    final queued = await _handleAddToQueue(
        assets: assets, folder: folder.name, announce: false);
    if (!mounted) return;
    Fluttertoast.showToast(
      msg: queued == 0
          ? '${folder.name}: everything is already queued'
          : 'Queued $queued of ${assets.length} from ${folder.name}',
    );
  }

  Future<UploadDestination?> _showDestinationPicker(bool mixed) async {
    return showDialog<UploadDestination>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: const Text('Upload Destination', style: TextStyle(color: Colors.white)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _destOption(ctx, UploadDestination.youtube, mixed),
            const SizedBox(height: 8),
            _destOption(ctx, UploadDestination.telegram, false),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  Widget _destOption(BuildContext ctx, UploadDestination dest, bool disabled) {
    final icons = {UploadDestination.youtube: Icons.videocam, UploadDestination.telegram: Icons.telegram};
    final labels = {UploadDestination.youtube: 'YouTube', UploadDestination.telegram: 'Telegram Saved Messages'};
    return Opacity(
      opacity: disabled ? 0.4 : 1.0,
      child: ListTile(
        leading: Icon(icons[dest], color: disabled ? Colors.grey : Colors.white),
        title: Text(labels[dest]!, style: TextStyle(color: disabled ? Colors.grey : Colors.white)),
        subtitle: disabled ? const Text('Not available for images/files', style: TextStyle(color: Colors.grey, fontSize: 11)) : null,
        enabled: !disabled,
        onTap: disabled ? null : () => Navigator.pop(ctx, dest),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        tileColor: Colors.grey[850],
      ),
    );
  }

  /// Asks the scheduler to fill every free slot.
  ///
  /// Nothing about *how many* lives here any more: `UploadScheduler.pump`
  /// owns the count, re-reads `concurrentUploads` on every pass and is
  /// re-entrant-safe, so this is just "there may be room now, go look".
  void _processNextIfNeeded() {
    if (widget.isSentinel) return;
    widget.scheduler.pump();
  }

  /// One file the upload of [job] can read, plus the asset it came from
  /// while that asset still exists.
  ///
  /// Returned only when the path exists *now*. `photo_manager` answers with
  /// a path it checked a moment earlier, and iOS reclaims the app's `tmp`
  /// whenever it is under pressure, so "the plugin said so" is not the same
  /// as "the bytes are there" — which is precisely what the queue rows
  /// reporting `PathNotFoundException` were showing.
  Future<_ResolvedSource?> _resolveSource(UploadJob job,
      {AssetEntity? known}) async {
    var asset = known ?? _findAsset(job.assetId);
    if (asset == null) {
      // The grid only holds the first page of each album, and a sync queues
      // the oldest videos first — exactly the ones that may not be loaded
      // here. Resolve by id rather than failing the upload as inaccessible.
      try {
        asset = await AssetEntity.fromId(job.assetId);
      } catch (_) {
        asset = null;
      }
    }

    File? file;
    if (asset != null) file = await _export(asset);

    // Only jobs written by a build that resolved paths at queue time still
    // carry one. It is a copy in tmp like any other, so it is checked and
    // never trusted.
    if (file == null && job.filePath != null) {
      final stored = File(job.filePath!);
      if (stored.existsSync()) file = stored;
    }

    if (file == null) return null;
    return _ResolvedSource(asset, file);
  }

  /// photo_manager's file for [asset], but only when it is really on disk.
  ///
  /// A path that has already gone is asked for once more: the plugin
  /// re-exports on a cache miss, so the second call writes the copy out
  /// again instead of handing back the same dead path. Two attempts, then
  /// null — the caller decides what a missing file means.
  Future<File?> _export(AssetEntity asset) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      File? candidate;
      try {
        candidate = await asset.file;
      } catch (e) {
        debugPrint('[Queue] asset export failed: $e');
        return null;
      }
      if (candidate != null && candidate.existsSync()) return candidate;
      if (candidate != null) {
        debugPrint('[Queue] exported copy is missing: ${candidate.path}');
      }
    }
    return null;
  }

  /// Shown when a job's file is not on the device any more — deleted from
  /// the gallery, or its exported copy reclaimed by iOS for want of storage.
  /// One source of truth with the scheduler, so the automatic requeue on
  /// load recognises exactly the message this page writes.
  static const String _missingFileError = UploadScheduler.missingFileError;

  /// Shown when the reason nothing resolves is that iOS no longer lets this
  /// app near the photo library. The two are easy to confuse — both surface
  /// as "the asset would not give me a file" — and only one of them is fixed
  /// by freeing storage. This is the other: the permission iOS takes away
  /// when the phone is under pressure, or that a Settings tap can restore.
  static const String _noPhotosAccessError =
      'Photos access is off for this app, so its files cannot be read — iOS '
      'revokes it when the iPhone runs low on storage. Turn it back on in '
      'Settings → Privacy → Photos, then tap Retry.';

  /// The message for a job whose file could not be produced, decided by
  /// asking *why*: no photo access says so, otherwise it really is a missing
  /// file. Split out so every failure path in this page reports the same
  /// honest reason instead of blaming storage for a revoked permission.
  Future<String> _missingFileMessage() async {
    try {
      final state = await PhotoManager.requestPermissionExtend();
      if (!state.hasAccess) return _noPhotosAccessError;
    } catch (_) {
      // Could not ask (plugin fault, unsupported platform): fall through to
      // the storage message rather than failing the check itself.
    }
    return _missingFileError;
  }

  /// Runs one claimed job: resolve the file, send it, then hand the space
  /// back.
  ///
  /// The queue is deliberately **live** in the Google-Backup sense: at most
  /// `concurrentUploads` jobs are ever in flight, each one materialises its
  /// own copy inside that slot, and the copy is deleted the moment the slot
  /// finishes — before the engine releases the slot and claims the next job.
  /// Nothing therefore accumulates across a night's backup, which is what
  /// used to fill the container until iOS started reclaiming files
  /// mid-upload (and, at that storage pressure, revoking camera/mic access
  /// app-wide).
  Future<void> _runUpload(UploadJob job) async {
    // Photos jobs never touch a file: PhotoKit posts the asset by reference,
    // so there is nothing to export, nothing to hold in `MediaCache` and
    // nothing for iOS to reclaim mid-upload. Handing it straight to the
    // adapter also keeps the whole container-hygiene story out of this path.
    if (job.isSharedAlbumJob) {
      await _runSharedAlbumPost(job);
      return;
    }
    final cache = MediaCache.instance;
    String? held;
    try {
      final first = await _resolveSource(job);
      if (first == null) {
        await widget.scheduler.markFailed(
            job.id, await _missingFileMessage());
        return;
      }
      // Held for as long as the send runs: the sweep only ever deletes
      // copies with no holder, so a file being read cannot be reclaimed
      // from under it.
      held = first.file.path;
      cache.retain(held);
      try {
        await _send(job, first.asset, first.file);
      } on FileSystemException {
        // The copy went away between resolving it and reading it. Fetch a
        // fresh one and run the whole send again, rather than failing a job
        // whose only problem was a file that no longer exists. Not eager:
        // the same path may be handed straight back, and photo_manager only
        // re-exports once it notices the file is really gone.
        await cache.release(held);
        held = null;
        final again = await _resolveSource(job, known: first.asset);
        if (again == null) {
          await widget.scheduler.markFailed(
              job.id, await _missingFileMessage());
          return;
        }
        held = again.file.path;
        cache.retain(held);
        await _send(job, again.asset, again.file);
      }
    } on UploadCancelled {
      // A pause asked this mid-file. Not a failure: the engine catches
      // it too and puts the job back in `pending` for resume to restart.
      rethrow;
    } catch (e) {
      await widget.scheduler.markFailed(job.id, await _friendlyError(e));
    } finally {
      // Eager, and awaited: the finished job's bytes go back to the device
      // *here*, so `UploadScheduler._drive` only releases the slot (and
      // claims the next job) once there is genuinely room for it. A paused
      // job frees its copy too — resuming re-exports from the asset.
      if (held != null) await cache.release(held, eager: true);
    }
    // Slot release and the "is there more work" kick belong to
    // `UploadScheduler._drive`, which awaits this future and then does both.
  }

  /// The one production Shared Album poster. Stateless, so a const instance
  /// here beats threading another constructor parameter through both the real
  /// copy of this page and its sentinel twin.
  static const PhotoKitSharedAlbumPoster _albumPoster =
      PhotoKitSharedAlbumPoster();

  /// Posts one photos job through the adapter and records the verdict with
  /// the queue's own `markCompleted` / `markFailed`.
  ///
  /// The ledger write below happens **only** after the poster says it
  /// re-fetched the album and found the asset in it — never on enqueue, never
  /// on "the request went out". That is the whole of duplicate protection.
  Future<void> _runSharedAlbumPost(UploadJob job) async {
    try {
      if (widget.scheduler.isCancelRequested(job.id)) {
        throw const UploadCancelled();
      }
      final albumId = job.photosAlbumId;
      if (albumId == null || albumId.isEmpty) {
        await widget.scheduler.markFailed(
          job.id,
          'This job has no destination album. Open Photos Sync Settings and choose one.',
        );
        return;
      }

      final result = await _albumPoster.post(
        assetId: job.assetId,
        albumId: albumId,
      );

      if (result.ok) {
        PhotosSyncStore.instance.markUploaded(job.assetId, albumId);
        await widget.scheduler.markCompleted(job.id);
        return;
      }

      await widget.scheduler.markFailed(
        job.id,
        _photosPostError(job, result),
      );
    } on UploadCancelled {
      // A pause asked this mid-flight. Not a failure: `_drive` puts it back
      // in `pending` for resume to restart, exactly like every other job.
      rethrow;
    } catch (e) {
      await widget.scheduler.markFailed(job.id, await _friendlyError(e));
    }
  }

  /// Turns an adapter verdict into the line under the row. Each code gets a
  /// sentence that tells the user what to *do*, because "failed" alone is
  /// what this queue used to show.
  static String _photosPostError(UploadJob job, SharedAlbumPostResult r) {
    final album = job.photosAlbumName ?? 'the shared album';
    switch (r.code) {
      case 'add_not_allowed':
        return 'iOS does not allow this app to post into “$album”. '
            'Reconfigure Photos Sync Settings.';
      case 'album_not_found':
      case 'not_a_shared_album':
        return 'The destination shared album is gone or is no longer a '
            'shared album. Reconfigure Photos Sync Settings.';
      case 'asset_not_found':
        return 'The photo is no longer in the library.';
      case 'not_authorized':
        return 'Photos access was revoked. Re-enable it in Settings.';
      case 'not_verified':
        return 'Photos accepted the change but the album does not show it '
            'yet. Retry in a moment — nothing was lost.';
      default:
        return 'Shared Album upload failed (${r.code})'
            '${r.error.isEmpty ? '' : ': ${r.error}'}';
    }
  }

  /// Everything that happens once the file exists: which destination, which
  /// credential, and how the verdict is recorded. Split out of [_runUpload]
  /// so the "the copy vanished" retry can run the entire send again over a
  /// freshly exported file.
  Future<void> _send(UploadJob job, AssetEntity? asset, File file) async {
    try {
      // A pause that landed while this job was being set up: stop before
      // reading a byte. The engine puts the job back in line; a pause is
      // not a failure.
      if (widget.scheduler.isCancelRequested(job.id)) {
        throw const UploadCancelled();
      }

      if (job.destination == UploadDestination.telegram) {
        final tel = widget.telegramService;
        if (tel == null) {
          await widget.scheduler.markFailed(job.id, 'Telegram not configured');
          return;
        }
        // The short UUID tag rides on the caption exactly as it does on the
        // YouTube title, so the two remote copies identify the same item.
        final tgCaption = job.folder != null && job.folder!.isNotEmpty
            ? '#${job.folder!.replaceAll(' ', '_')}\n${job.taggedTitle}'
            : job.taggedTitle;
        final result = await tel.uploadToSavedMessages(
          file.path,
          caption: tgCaption,
          onStatus: (msg) => widget.scheduler.setStatusMessage(job.id, msg),
          videoWidth: asset?.width ?? 0,
          videoHeight: asset?.height ?? 0,
          videoDuration: asset?.duration ?? 0,
          thumbBytes: asset != null ? await _telegramThumb(asset) : null,
          videoHint: asset?.type == AssetType.video ? true : null,
          shouldAbort: () => widget.scheduler.isCancelRequested(job.id),
        );
        // Record the real message id so the TG badge can later be verified
        // against Telegram instead of being trusted forever. Only a numeric
        // id is usable — dumping the raw RPC result here would leave a value
        // that can never be probed, forcing every upload onto caption search.
        final sentId = TelegramService.extractSentMessageId(result);
        await widget.scheduler.markCompleted(
          job.id,
          telegramMessageId: sentId?.toString() ?? '',
          // Whose account this landed in — the "Telegram today" number
          // follows the phone number signed in, not the device.
          telegramAccountId: tel.accountKey ?? '',
        );
        if (sentId != null && job.uuid != null) {
          await MediaIndex.instance.link(
            uuid: job.uuid!,
            telegramMessageId: sentId.toString(),
            telegramAccountKey: tel.accountKey ?? '',
            title: job.title,
          );
        }
        widget.scheduler.clearDeletedOnTelegram(job.id);
      } else {
        // Google access tokens live about an hour, and a long queue
        // outlives one. Ask for a current token per job instead of trusting
        // the value this page was built with — a stale token makes every
        // later YouTube job fail while Telegram happily keeps uploading,
        // which is exactly how a day's 15 never gets finished.
        final initial =
            await widget.accountManager.getAccessToken() ?? widget.accessToken;
        if (initial == null) {
          await widget.scheduler.markFailed(job.id, 'Not signed in');
          return;
        }
        var token = initial;
        // `file` is promoted by the null check above, but not inside a
        // closure — take the definite non-null reference once, here.
        final source = file;

        Future<String?> send() => YouTubeUploader(
              token,
              selectedChannelId: job.channelId,
            ).uploadResumableFile(
              file: source,
              title: job.taggedTitle,
              description: 'Uploaded via Flutter app',
              onProgress: (p) => widget.scheduler.markProgress(job.id, p),
              shouldAbort: () => widget.scheduler.isCancelRequested(job.id),
            );

        String? videoId;
        try {
          videoId = await send();
        } catch (e) {
          if (!_looksLikeAuthFailure(e)) rethrow;
          // The credential died mid-session: refresh once and run the upload
          // again rather than failing a job that only ever needed a valid
          // token.
          final fresh =
              await widget.accountManager.getAccessToken(forceRefresh: true);
          if (fresh == null || fresh == token) rethrow;
          token = fresh;
          widget.scheduler
              .setStatusMessage(job.id, 'Session refreshed — retrying…');
          videoId = await send();
        }

        if (videoId != null && videoId.isNotEmpty) {
          await MediaIndex.instance.link(
            uuid: job.uuid ?? '',
            youtubeVideoId: videoId,
            title: job.title,
          );
        }

        if (videoId != null && job.folder != null && job.folder!.isNotEmpty) {
          try {
            widget.scheduler.setStatusMessage(job.id, 'Adding to folder "${job.folder}"…');
            await YouTubeUploader(token, selectedChannelId: job.channelId)
                .addVideoToPlaylist(videoId, job.folder!);
          } catch (_) {
            // Folder creation is best-effort
          }
        }

        await widget.scheduler.markCompleted(job.id, youtubeVideoId: videoId ?? '');
      }
    } on FileSystemException {
      // The file stopped existing mid-send (`PathNotFoundException` from a
      // read, a length check, an open). Never recorded as a dead job here:
      // `_runUpload` exports a fresh copy and runs the send again.
      rethrow;
    } on UploadCancelled {
      // A pause asked for this mid-file. Not a failure: the engine catches
      // it too and puts the job back to `pending` for resume to restart.
      rethrow;
    } catch (e) {
      await widget.scheduler.markFailed(job.id, await _friendlyError(e));
    }
  }

  /// The message a failed row shows. Raw exceptions are for the log; a
  /// person reading the queue needs to know whether tapping Retry can help.
  Future<String> _friendlyError(Object e) async {
    if (e is FileSystemException) {
      // Both attempts to fetch a fresh copy have already run by the time
      // this is reached, so the file really is not on the device any more —
      // or this app is no longer allowed to read it. Ask which.
      return _missingFileMessage();
    }
    const prefix = 'Bad state: ';
    final s = e.toString();
    return s.startsWith(prefix) ? s.substring(prefix.length) : s;
  }

  /// Whether [e] is the shape YouTube returns when the bearer token is no
  /// longer usable — the one failure worth retrying with a fresh credential
  /// instead of marking the job dead.
  bool _looksLikeAuthFailure(Object e) {
    final s = e.toString().toLowerCase();
    return s.contains('401') ||
        s.contains('403') ||
        s.contains('unauthorized') ||
        s.contains('invalid credential') ||
        s.contains('invalid_credentials') ||
        s.contains('authentication') ||
        s.contains('auth error');
  }

  AssetEntity? _findAsset(String assetId) {
    for (final v in _galleryVideos) {
      if (v.id == assetId) return v;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (_showPicker) return _buildPickerView();
    return _buildQueueView();
  }

  /// Memoized grid thumbnails, oldest first (a hit re-inserts to refresh
  /// its place, so eviction is least-recently-used rather than plain age).
  ///
  /// Bounded because each entry holds a decoded ~300×420 frame for the life
  /// of the page and the grid can scroll through the whole gallery: without
  /// a cap the cache grew with everything the user had ever scrolled past —
  /// and there used to be two copies of this page keeping one each.
  final Map<String, Future<Uint8List?>> _thumbnailCache = {};

  /// Entries past this fall off the front of [_thumbnailCache]. Comfortably
  /// more than a screenful of the 3-column grid, so scrolling never shows a
  /// tile that was evicted while still on screen.
  static const int _maxThumbnailCache = 200;

  /// Memoized: the grid passes this into a FutureBuilder, and rebuilding with
  /// a fresh future re-requested every thumbnail on each scheduler notification.
  Future<Uint8List?> _safeThumbnail(AssetEntity video) {
    final cached = _thumbnailCache.remove(video.id);
    if (cached != null) {
      _thumbnailCache[video.id] = cached;
      return cached;
    }
    final fresh = _loadThumbnail(video);
    _thumbnailCache[video.id] = fresh;
    if (_thumbnailCache.length > _maxThumbnailCache) {
      _thumbnailCache.remove(_thumbnailCache.keys.first);
    }
    return fresh;
  }

  Future<Uint8List?> _loadThumbnail(AssetEntity video) async {
    if (_isDisposed) return null;
    try {
      final data = await video.thumbnailDataWithSize(const ThumbnailSize(300, 420));
      if (_isDisposed) return null;
      return data;
    } catch (_) {
      return null;
    }
  }

  /// A JPEG frame to send with a Telegram upload. Telegram never generates a
  /// preview for an uploaded video itself — official clients always attach
  /// one — so without this the message arrives in Saved Messages with no
  /// thumbnail. The first rendition that fits the API's ~200 KB thumb budget
  /// wins, and a frame that never fits is dropped rather than failing the
  /// upload.
  Future<Uint8List?> _telegramThumb(AssetEntity asset) async {
    if (asset.type == AssetType.audio || asset.type == AssetType.other) {
      return null;
    }
    const maxBytes = 190 * 1024;
    const attempts = [
      (ThumbnailSize.square(320), 80),
      (ThumbnailSize.square(240), 70),
      (ThumbnailSize.square(160), 60),
    ];
    for (final (size, quality) in attempts) {
      if (_isDisposed) return null;
      try {
        final bytes =
            await asset.thumbnailDataWithSize(size, quality: quality);
        if (bytes == null) return null;
        if (bytes.length <= maxBytes) return bytes;
      } catch (_) {
        return null;
      }
    }
    return null;
  }

  void _updateCurrentMonth() {
    if (!_scrollCtrl.hasClients || _galleryVideos.isEmpty) return;
    final viewportWidth = MediaQuery.of(context).size.width;
    const crossAxisCount = 3;
    const crossAxisSpacing = 6.0;
    const mainAxisSpacing = 6.0;
    const padding = 16.0;
    final availableWidth = viewportWidth - padding;
    final itemWidth = (availableWidth - (crossAxisCount - 1) * crossAxisSpacing) / crossAxisCount;
    final itemHeight = itemWidth / 0.7;
    final rowHeight = itemHeight + mainAxisSpacing;
    final totalRows = (_galleryVideos.length / crossAxisCount).ceil();
    if (totalRows == 0) return;
    final offset = _scrollCtrl.offset;
    final row = (offset / rowHeight).floor().clamp(0, totalRows - 1);
    final index = (row * crossAxisCount).clamp(0, _galleryVideos.length - 1);
    final video = _galleryVideos[index];
    final dateStr = DateFormat('MMM d yyyy').format(video.createDateTime);
    if (_headerDateNotifier.value != dateStr) {
      _headerDateNotifier.value = dateStr;
    }
  }

  Widget _buildPickerView() {
    final alreadyInQueue = <String>{};
    final uploadedToYoutube = <String>{};
    final uploadedToTelegram = <String>{};
    for (final j in widget.scheduler.jobs) {
      if (j.status != JobStatus.completed) {
        alreadyInQueue.add(j.assetId);
      } else {
        // Both badges answer "is it still there", not "did it once
        // upload" — a copy deleted on the service must stop claiming credit.
        if (widget.scheduler.isOnYoutube(j)) uploadedToYoutube.add(j.assetId);
        if (widget.scheduler.isOnTelegram(j)) uploadedToTelegram.add(j.assetId);
      }
    }

    final folderIds = widget.folderStore
        ?.filterIds(FolderScope.local, _selectedFolderId);
    final inFolder = folderIds == null
        ? _galleryVideos
        : _galleryVideos.where((v) => folderIds.contains(v.id)).toList();

    final filtered = inFolder.where((v) {
      if (_localTabIndex == 0) return v.type == AssetType.video;
      if (_localTabIndex == 1) return v.type == AssetType.image;
      return v.type == AssetType.audio || v.type == AssetType.other;
    }).toList();

    // Counts behind the V/P/F tooltips, taken from the folder in view so
    // they agree with what the grid will show after a switch.
    final videoCount = inFolder.where((v) => v.type == AssetType.video).length;
    final photoCount = inFolder.where((v) => v.type == AssetType.image).length;
    final fileCount = inFolder
        .where((v) => v.type == AssetType.audio || v.type == AssetType.other)
        .length;

    final inSelectedFolder = _selectedFolderId != null;

    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        title: ValueListenableBuilder<String?>(
          valueListenable: _headerDateNotifier,
          builder: (_, dateStr, __) => Text(
            dateStr != null ? 'Local - $dateStr' : 'Local',
          ),
        ),
        actions: [
          if (widget.folderStore != null && _selectedForQueue.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.folder, color: Colors.amber),
              tooltip: 'Move to folder',
              onPressed: () => showMoveToFolderSheet(
                context,
                store: widget.folderStore!,
                scope: FolderScope.local,
                itemIds: [for (final a in _selectedForQueue) a.id],
              ),
            ),
          // Counted against the same per-destination rule the routing uses,
          // so a video already on Telegram (or deleted from it) is picked up
          // here instead of being silently skipped by the queue call.
          if (_addToQueueCount(_selectedForQueue) > 0)
            TextButton(
              onPressed: () async {
                await _handleAddToQueue(
                  assets: _selectedForQueue.toList(),
                  clearSelection: true,
                );
                _setShowPicker(false);
              },
              child: Text(
                  'Add ${_addToQueueCount(_selectedForQueue)} to Queue'),
            ),
          if (_selectedForQueue.isNotEmpty)
            IconButton(
              icon: Icon(Icons.delete_outline, color: Colors.red[300]),
              onPressed: () => _deleteSelected(),
            ),
          // The media filters moved up here from their own row: one letter
          // each keeps all three narrow enough to live in the bar, and the
          // grid gets the full height the old row used to eat.
          _buildAppBarTab(0, 'V', videoCount),
          _buildAppBarTab(1, 'P', photoCount),
          _buildAppBarTab(2, 'F', fileCount),
          // Phone-data screens (C/L/N/T) next to the media filters: each
          // letter pushes its own list — contacts, call logs, notes, texts.
          ...phoneDataBarButtons(context, accent: Colors.green),
          IconButton(
            icon: const Icon(Icons.queue_rounded),
            onPressed: () => _setShowPicker(false),
          ),
        ],
      ),
      body: _galleryVideos.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : Column(
              children: [
                // The V/P/F filters live in the app bar now, so this is only
                // the clearance the tab row used to provide under the
                // transparent bar — the grid starts right below it.
                SizedBox(
                  height:
                      MediaQuery.of(context).padding.top + kToolbarHeight + 8,
                ),
                if (widget.folderStore != null)
                  FolderStrip(
                    store: widget.folderStore!,
                    scope: FolderScope.local,
                    selectedId: _selectedFolderId,
                    onSelected: (id) => setState(() {
                      _selectedFolderId = id;
                      _selectedForQueue.clear();
                    }),
                    onUploadFolder: _uploadFolder,
                  ),
                Expanded(
                  child: filtered.isEmpty
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                  inSelectedFolder
                                      ? Icons.folder_open
                                      : Icons.perm_media,
                                  size: 48,
                                  color: Colors.grey[600]),
                              const SizedBox(height: 12),
                              Text(
                                inSelectedFolder
                                    ? 'Nothing in this folder yet'
                                    : 'No ${_localTabIndex == 0 ? 'videos' : _localTabIndex == 1 ? 'images' : 'files'} here',
                                style: TextStyle(color: Colors.grey[400]),
                              ),
                              if (inSelectedFolder)
                                Padding(
                                  padding: const EdgeInsets.only(top: 6),
                                  child: Text(
                                      'Long-press a tile to drag it in here',
                                      style: TextStyle(
                                          color: Colors.grey[600],
                                          fontSize: 12)),
                                ),
                            ],
                          ),
                        )
                      : GridView.builder(
                    controller: _scrollCtrl,
                    padding: const EdgeInsets.fromLTRB(8, 4, 8, 8),
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 3, crossAxisSpacing: 6, mainAxisSpacing: 6,
                      childAspectRatio: 0.7),
                    itemCount: filtered.length,
                    itemBuilder: (_, i) {
                      final v = filtered[i];
                      final selected = _selectedForQueue.contains(v);
                      final inQueue = alreadyInQueue.contains(v.id);
                      final onYt = uploadedToYoutube.contains(v.id);
                      final onTg = uploadedToTelegram.contains(v.id);
                      // With several tiles picked, a long-press on one of
                      // them opens the "move selected to folders" sheet; the
                      // drag-to-chip gesture keeps the tile when nothing is
                      // picked. One long-press cannot be both.
                      final moveSelection =
                          _selectedForQueue.length > 1 && selected;
                      // Selection is open on every tile — queued, uploaded
                      // or untouched — so folders and delete work across the
                      // whole library; the queue button still counts only
                      // what could really get another job.
                      final tile = GestureDetector(
                        onTap: () {
                          setState(() {
                            if (selected) {
                              _selectedForQueue.remove(v);
                            } else {
                              _selectedForQueue.add(v);
                            }
                          });
                        },
                        onLongPress:
                            moveSelection ? _moveSelectionToFolder : null,
                        onDoubleTap: () {
                          // The grid is filtered per tab while the player is
                          // given one list — the index has to come from that
                          // exact list or the viewer opens on the wrong item.
                          // Queue/YT/TG state never blocks opening a tile.
                          if (v.type == AssetType.video) {
                            final reel = filtered
                                .where((x) => x.type == AssetType.video)
                                .toList();
                            final reelIndex = reel.indexOf(v);
                            if (reelIndex < 0) return;
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => ReelPlayerPage(
                                  videos: reel,
                                  initialIndex: reelIndex,
                                ),
                              ),
                            );
                          } else if (v.type == AssetType.image) {
                            final photos = filtered
                                .where((x) => x.type == AssetType.image)
                                .toList();
                            final photoIndex = photos.indexOf(v);
                            if (photoIndex < 0) return;
                            Navigator.of(context).push(
                              MaterialPageRoute(
                                builder: (_) => LocalPhotoViewer(
                                  photos: photos,
                                  initialIndex: photoIndex,
                                ),
                              ),
                            );
                          }
                        },
                        child: Stack(
                          children: [
                            FutureBuilder<Uint8List?>(
                              future: _safeThumbnail(v),
                              builder: (_, snap) => snap.hasData
                                  ? Image.memory(snap.data!, fit: BoxFit.cover, width: double.infinity, height: double.infinity)
                                  : Container(color: Colors.grey[800]),
                            ),
                            if (inQueue)
                              Positioned(
                                top: 4, left: 4,
                                child: Container(
                                  color: Colors.blueGrey,
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                  child: const Text('In Queue', style: TextStyle(color: Colors.white, fontSize: 8)),
                                ),
                              ),
                            if (onYt || onTg)
                              Positioned(
                                top: 4, left: 4,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (onYt)
                                      Container(
                                        color: Colors.red,
                                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                        child: const Text('YT', style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold)),
                                      ),
                                    if (onTg)
                                      Container(
                                        color: Colors.blue,
                                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                        child: const Text('TG', style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold)),
                                      ),
                                  ],
                                ),
                              ),
                            if (widget.folderStore != null)
                              Positioned(
                                left: 4, bottom: 4,
                                child: FolderTags(
                                  store: widget.folderStore!,
                                  scope: FolderScope.local,
                                  itemId: v.id,
                                ),
                              ),
                            if (selected)
                              Container(
                                decoration: BoxDecoration(
                                  color: Colors.black38,
                                  border: Border.all(color: Colors.greenAccent, width: 3),
                                ),
                                child: Center(
                                  child: Icon(Icons.check_circle, color: Colors.greenAccent, size: 30),
                                ),
                              ),
                          ],
                        ),
                      );
                      if (moveSelection) return tile;
                      return LongPressDraggable<List<String>>(
                        data: selected
                            ? [for (final a in _selectedForQueue) a.id]
                            : [v.id],
                        feedback: Material(
                          color: Colors.transparent,
                          child: Container(
                            width: 92,
                            height: 116,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: Colors.green.shade700
                                  .withValues(alpha: 0.92),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: Colors.white24),
                            ),
                            child: const Icon(Icons.play_arrow,
                                color: Colors.white, size: 36),
                          ),
                        ),
                        childWhenDragging:
                            Opacity(opacity: 0.3, child: tile),
                        child: tile,
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }

  /// One media filter in the app bar: a single letter (V/P/F) with the full
  /// name and the live count of the folder in view as its tooltip. Tapping
  /// it swaps the grid exactly as the old tab row did.
  Widget _buildAppBarTab(int index, String letter, int count) {
    const labels = ['Videos', 'Photos', 'Files'];
    final selected = _localTabIndex == index;
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: Tooltip(
        message: '${labels[index]} ($count)',
        child: GestureDetector(
          onTap: () => _setLocalTabIndex(index),
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: 26,
            height: 26,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? Colors.green : Colors.grey[900],
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                  color: selected ? Colors.green : Colors.grey[700]!),
            ),
            child: Text(
              letter,
              style: TextStyle(
                  color: selected ? Colors.white : Colors.grey[400],
                  fontSize: 12,
                  fontWeight: FontWeight.bold),
            ),
          ),
        ),
      ),
    );
  }

  String _statusLabel(JobStatus s) {
    switch (s) {
      case JobStatus.pending: return 'Pending';
      case JobStatus.uploading: return 'Uploading';
      case JobStatus.completed: return 'Completed';
      case JobStatus.failed: return 'Failed';
      case JobStatus.scheduled: return 'Scheduled';
    }
  }

  Color _statusColor(JobStatus s) {
    switch (s) {
      case JobStatus.pending: return Colors.orange;
      case JobStatus.uploading: return Colors.blue;
      case JobStatus.completed: return Colors.green;
      case JobStatus.failed: return Colors.red;
      case JobStatus.scheduled: return Colors.blueGrey;
    }
  }

  IconData _statusIcon(JobStatus s) {
    switch (s) {
      case JobStatus.pending: return Icons.hourglass_empty;
      case JobStatus.uploading: return Icons.cloud_upload;
      case JobStatus.completed: return Icons.check_circle;
      case JobStatus.failed: return Icons.error;
      case JobStatus.scheduled: return Icons.schedule;
    }
  }

  /// Shown while storage cannot be read: the queue below may be showing
  /// nothing while the real one is still on disk, and no save is allowed
  /// until a read succeeds. Tapping Retry re-attempts it at once instead of
  /// waiting for the next heartbeat.
  Widget _storageBanner() {
    if (!widget.scheduler.writesBlocked &&
        !MediaIndex.instance.writesBlocked) {
      return const SizedBox.shrink();
    }
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.amber.shade900,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.amber),
      ),
      child: Row(
        children: [
          const Icon(Icons.sd_storage, color: Colors.amber, size: 20),
          const SizedBox(width: 10),
          const Expanded(
            child: Text(
              'Storage could not be read — the queue may be incomplete and '
              'changes are not being saved. Usually fixed by unlocking the '
              'device and retrying.',
              style: TextStyle(color: Colors.white, fontSize: 13),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: _retryStorageIfNeeded,
            child: const Text('Retry',
                style: TextStyle(color: Colors.amber, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  Widget _buildQueueView() {
    // Both counters answer for the account in view: YouTube's 15-a-day is
    // per channel, Telegram's uploads belong to the signed-in phone number.
    final channel = widget.accountManager.selectedChannel;
    final ytToday =
        widget.scheduler.todayYoutubeCountForChannel(channel?.id);
    // Telegram is a backlog ratio, not a calendar one: done out of everything
    // still owed, so `222/2937` moves the moment an upload finishes.
    final (tgDone, tgTotal) = widget.scheduler
        .telegramSyncProgressForAccount(widget.telegramService?.accountKey);
    final tgPhone = widget.telegramService?.accountPhone;
    final paused = widget.scheduler.paused;
    final all = widget.scheduler.jobs;
    // YouTube's schedule has its own day-by-day card (built below), so those
    // rows are taken out of the flat list here — otherwise every planned
    // YouTube upload would be rendered twice, once in the card and once in
    // this list, and the page counts would add up to more work than exists.
    final scheduled = widget.scheduler.scheduledJobs
        .where((j) => !j.uploadedToYoutube)
        .toList();
    final completed = widget.scheduler.completedJobs.toList();
    final failed = widget.scheduler.failedJobs.toList();

    // The live window: only `concurrentUploads` jobs are ever "Active" —
    // the ones the engine is running, topped up with the next pending rows
    // it is about to claim. Everything else is backlog and waits in
    // "Waiting" until a slot frees, at which point the finished job's copy
    // is already off the disk (released eagerly by `_runUpload`) and the
    // next rows slide up into the window. Nothing is dropped; the list just
    // no longer opens at 3000.
    final active = widget.scheduler.activeWindow;
    final waiting = widget.scheduler.waitingJobs;
    final slots = widget.scheduler.concurrentUploads;

    // Every section pages over **its own** list with **its own** index, and
    // carries its pager on its own header. One shared pager could only ever
    // sit somewhere on the page, and it ended up below Completed's pager —
    // so the control for the backlog read as though it moved the history.
    //
    // Completed history is paginated like everything else, but never mixed
    // into the live list: it used to be, and that is why the pager read 150
    // pages and never moved — an upload finishing simply traded its place
    // in Active for a place in Completed, so the total stayed the same from
    // the first minute to the last even as the backlog drained.
    final waitingAt = _clampPage(_queuePage, waiting.length);
    if (waitingAt.page != _queuePage) {
      _queuePage = waitingAt.page;
      if (!widget.isSentinel) _savedQueuePage = waitingAt.page;
    }
    final scheduledAt = _clampPage(_scheduledPage, scheduled.length);
    if (scheduledAt.page != _scheduledPage) {
      _scheduledPage = scheduledAt.page;
      if (!widget.isSentinel) _savedScheduledPage = scheduledAt.page;
    }
    final failedAt = _clampPage(_failedPage, failed.length);
    if (failedAt.page != _failedPage) {
      _failedPage = failedAt.page;
      if (!widget.isSentinel) _savedFailedPage = failedAt.page;
    }
    final completedAt = _clampPage(_completedPage, completed.length);
    if (completedAt.page != _completedPage) {
      _completedPage = completedAt.page;
      if (!widget.isSentinel) _savedCompletedPage = completedAt.page;
    }

    // One page of each section. Active is the whole window — it is at most
    // `concurrentUploads` rows, so paging it would only ever hide the upload
    // that is in flight.
    final pageActive = active;
    final pageWaiting = _pageOf(waiting, _queuePage);
    final pageScheduled = _pageOf(scheduled, _scheduledPage);
    final pageFailed = _pageOf(failed, _failedPage);
    final pageCompleted = _pageOf(completed, _completedPage);

    // The photos card lives on this page but is not part of the queue's own
    // rendering: it reports on photos jobs while Active/Waiting/Failed below
    // keep rendering them like any other job. The sentinel copy must not
    // mount it — it would hang a second listener on the controller for a
    // page nobody is looking at, which is the same reason it adds no
    // scheduler listener.
    final photosCard =
        (widget.photosSync != null && !widget.isSentinel)
        ? PhotosSyncCard(controller: widget.photosSync!)
        : null;

    return Scaffold(
      backgroundColor: Colors.black,
      extendBodyBehindAppBar: true,
      appBar: AppBar(
        title: Text(widget.telegramService != null && widget.scheduler.jobs.any((j) => j.destination == UploadDestination.telegram)
            ? 'Queue (Telegram)'
            : 'Upload Queue'),
        actions: [
          IconButton(
            icon: paused
                ? const Icon(Icons.play_circle, color: Colors.green)
                : const Icon(Icons.pause_circle, color: Colors.amber),
            tooltip: paused ? 'Resume whole queue' : 'Pause whole queue',
            onPressed: () => widget.scheduler.setPaused(!paused),
          ),
          if (all.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.delete_sweep, color: Colors.redAccent),
              tooltip: 'Clear whole queue',
              onPressed: _confirmClearQueue,
            ),
          if (failed.isNotEmpty)
            IconButton(icon: const Icon(Icons.refresh), onPressed: () => widget.scheduler.retryAllFailed()),
          IconButton(
            icon: const Icon(Icons.photo_library),
            onPressed: () {
              _loadGallery();
              _setShowPicker(true);
            },
          ),
        ],
      ),
      body: all.isEmpty && photosCard == null
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _storageBanner(),
                  Icon(Icons.cloud_upload_outlined, size: 64, color: Colors.grey[600]),
                  const SizedBox(height: 16),
                  Text('Queue is empty', style: TextStyle(color: Colors.grey[400], fontSize: 18)),
                  const SizedBox(height: 8),
                  Text('Tap + to select videos', style: TextStyle(color: Colors.grey[600])),
                  const SizedBox(height: 24),
                  ElevatedButton.icon(
                    icon: const Icon(Icons.add),
                    label: const Text('Local'),
                    onPressed: () {
                      _loadGallery();
                      _setShowPicker(true);
                    },
                  ),
                ],
              ),
            )
          : ListView(
              controller: _queueScrollCtrl,
              padding: EdgeInsets.only(
                top: MediaQuery.of(context).padding.top + kToolbarHeight + 12,
                left: 12, right: 12, bottom: 12),
              children: [
                _storageBanner(),
                // An empty queue still shows the photos card, so a fresh
                // install can configure and start a sync before anything has
                // been uploaded — followed by the same empty hint as above.
                if (photosCard != null) ...[
                  photosCard,
                  const SizedBox(height: 16),
                ],
                if (all.isEmpty) ...[
                  Icon(Icons.cloud_upload_outlined, size: 64, color: Colors.grey[600]),
                  const SizedBox(height: 16),
                  Text('Queue is empty', style: TextStyle(color: Colors.grey[400], fontSize: 18)),
                  const SizedBox(height: 8),
                  Text('Tap + to select videos', style: TextStyle(color: Colors.grey[600])),
                  const SizedBox(height: 24),
                  ElevatedButton.icon(
                    icon: const Icon(Icons.add),
                    label: const Text('Local'),
                    onPressed: () {
                      _loadGallery();
                      _setShowPicker(true);
                    },
                  ),
                  const SizedBox(height: 24),
                ],
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.grey[900],
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.videocam, color: Colors.red, size: 18),
                          const SizedBox(width: 8),
                          // Expanded, not Flexible + Spacer: the label takes
                          // whatever is left, so the count is pinned to the
                          // right edge no matter how long the channel name is.
                          Expanded(
                            child: Text(
                                channel != null &&
                                        widget.accountManager.channels.length > 1
                                    ? 'YouTube Today · ${channel.title}'
                                    : 'YouTube Today',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: Colors.grey[300], fontSize: 13)),
                          ),
                          const SizedBox(width: 8),
                          Text('$ytToday/${UploadScheduler.youtubeDailyLimit}',
                              textAlign: TextAlign.right,
                              style: TextStyle(color: Colors.grey[300], fontWeight: FontWeight.bold)),
                        ],
                      ),
                      const SizedBox(height: 6),
                      TweenAnimationBuilder<double>(
                        tween: Tween(begin: 0, end: ytToday / UploadScheduler.youtubeDailyLimit),
                        duration: const Duration(milliseconds: 500),
                        builder: (_, v, __) => ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: v,
                            minHeight: 5,
                            backgroundColor: Colors.grey[800],
                            color: ytToday >= UploadScheduler.youtubeDailyLimit ? Colors.red : Colors.red,
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          const Icon(Icons.telegram, color: Colors.blue, size: 18),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                                tgPhone != null
                                    ? 'Telegram Sync · $tgPhone'
                                    : 'Telegram Sync',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(color: Colors.grey[300], fontSize: 13)),
                          ),
                          const SizedBox(width: 8),
                          Text('$tgDone/$tgTotal',
                              textAlign: TextAlign.right,
                              style: TextStyle(color: Colors.grey[300], fontWeight: FontWeight.bold)),
                        ],
                      ),
                      const SizedBox(height: 6),
                      TweenAnimationBuilder<double>(
                        tween: Tween(
                            begin: 0,
                            end: tgTotal > 0 ? tgDone / tgTotal : 0.0),
                        duration: const Duration(milliseconds: 500),
                        builder: (_, v, __) => ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: v,
                            minHeight: 5,
                            backgroundColor: Colors.grey[800],
                            color: Colors.blue,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (paused) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    decoration: BoxDecoration(
                      color: Colors.amber.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: Colors.amber.withValues(alpha: 0.5)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.pause_circle, color: Colors.amber, size: 18),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Queue paused — running uploads are stopping, nothing new starts until you resume',
                            style: TextStyle(color: Colors.amber[200], fontSize: 12),
                          ),
                        ),
                        TextButton(
                          onPressed: () => widget.scheduler.setPaused(false),
                          child: const Text('Resume',
                              style: TextStyle(color: Colors.green, fontSize: 12)),
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 16),

                // Section order is deliberate: what is running, then what is
                // waiting its turn, then what is planned for a later day,
                // then what has already gone up, and failures last. The eye
                // follows a file's life downwards, and the only thing worth
                // stopping for is work that has not finished yet.
                if (pageActive.isNotEmpty) ...[
                  // At most `concurrentUploads` rows, so it is shown whole
                  // and carries no pager — there is never a second page of
                  // "what is running right now".
                  _sectionHeader(
                    title: 'Active (${pageActive.length}/$slots)',
                    page: 0,
                    totalPages: 1,
                    onSelect: _noopPage,
                  ),
                  ...pageActive.map((job) => _buildJobTile(job)),
                  const SizedBox(height: 16),
                ],

                if (pageWaiting.isNotEmpty) ...[
                  _sectionHeader(
                    key: _waitingKey,
                    title: 'Waiting (${waiting.length})',
                    page: _queuePage,
                    totalPages: waitingAt.pages,
                    onSelect: _gotoQueuePage,
                  ),
                  ...pageWaiting.map((job) => _buildJobTile(job)),
                  const SizedBox(height: 16),
                ],

                if (pageScheduled.isNotEmpty) ...[
                  _sectionHeader(
                    key: _scheduledKey,
                    title: 'Scheduled (${scheduled.length})',
                    page: _scheduledPage,
                    totalPages: scheduledAt.pages,
                    onSelect: _gotoScheduledPage,
                  ),
                  ...pageScheduled.map((job) => _buildJobTile(job)),
                  const SizedBox(height: 16),
                ],

                // YouTube's plan belongs with the scheduled work rather than
                // at the top of the page: it is the same thing — files
                // waiting for their day — just the half that only fits on
                // screen one day at a time.
                _buildYoutubeScheduleCard(),

                // History sits above failures on purpose: "did it go up?"
                // is asked far more often than "what broke?", and a retry
                // button buried under a thousand finished uploads is a
                // retry button nobody presses.
                if (pageCompleted.isNotEmpty) ...[
                  _sectionHeader(
                    key: _completedKey,
                    title: 'Completed (${completed.length})',
                    page: _completedPage,
                    totalPages: completedAt.pages,
                    onSelect: _gotoCompletedPage,
                  ),
                  ...pageCompleted.map((job) => _buildJobTile(job)),
                  const SizedBox(height: 16),
                ],

                if (pageFailed.isNotEmpty) ...[
                  _sectionHeader(
                    key: _failedKey,
                    title: 'Failed (${failed.length})',
                    page: _failedPage,
                    totalPages: failedAt.pages,
                    onSelect: _gotoFailedPage,
                    color: Colors.red[400],
                  ),
                  ...pageFailed.map((job) => _buildJobTile(job)),
                  const SizedBox(height: 16),
                ],
              ],
            ),
    );
  }

  /// Placeholder for a section that has no pager at all (Active): keeps the
  /// header's call sites uniform without a control that would do nothing.
  void _noopPage(int page) {}

  /// One section's header: its name and total on the left, **its own** pager
  /// on the right.
  ///
  /// The pager lives on the header of the list it moves, for every section.
  /// That is the point of the layout: the queue used to carry one pager at
  /// the very bottom of the page — underneath Completed's own pager — so
  /// paging Waiting looked like it was moving the history, and the control
  /// for the section you were reading was nowhere near it.
  Widget _sectionHeader({
    Key? key,
    required String title,
    required int page,
    required int totalPages,
    required void Function(int) onSelect,
    Color? color,
  }) {
    return Padding(
      key: key,
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: color ?? Colors.grey[400],
                  fontSize: 13,
                  fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(width: 8),
          _sectionPager(page: page, totalPages: totalPages, onSelect: onSelect),
        ],
      ),
    );
  }

  /// `|‹‹ ‹ 12/150 › ››|` — the compact control a section header carries.
  ///
  /// First and last are kept even at this size: the full pager's page-number
  /// chips exist so the end of a 150-page backlog is one tap away rather
  /// than 149, and that reason does not get smaller with the control.
  Widget _sectionPager({
    required int page,
    required int totalPages,
    required void Function(int) onSelect,
  }) {
    if (totalPages <= 1) return const SizedBox.shrink();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _pagerButton(
          icon: Icons.first_page,
          enabled: page > 0,
          tooltip: 'First page',
          onTap: () => onSelect(0),
        ),
        _pagerButton(
          icon: Icons.chevron_left,
          enabled: page > 0,
          tooltip: 'Previous page',
          onTap: () => onSelect(page - 1),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            '${page + 1}/$totalPages',
            style: TextStyle(
                color: Colors.grey[400],
                fontSize: 11,
                fontWeight: FontWeight.w600),
          ),
        ),
        _pagerButton(
          icon: Icons.chevron_right,
          enabled: page < totalPages - 1,
          tooltip: 'Next page',
          onTap: () => onSelect(page + 1),
        ),
        _pagerButton(
          icon: Icons.last_page,
          enabled: page < totalPages - 1,
          tooltip: 'Last page ($totalPages)',
          onTap: () => onSelect(totalPages - 1),
        ),
      ],
    );
  }

  /// One page of [list], cut without touching the list itself.
  static List<UploadJob> _pageOf(List<UploadJob> list, int page) => list
      .skip(page * _queuePageSize)
      .take(_queuePageSize)
      .toList();

  /// [page] clamped to the pages [count] really has, plus that page count.
  ///
  /// Every list here shrinks as work drains (and again whenever a row is
  /// swiped away), so an index left behind at 149 would point past the end
  /// on the very next build.
  static ({int page, int pages}) _clampPage(int page, int count) {
    var pages = (count + _queuePageSize - 1) ~/ _queuePageSize;
    if (pages < 1) pages = 1;
    if (page > pages - 1) page = pages - 1;
    if (page < 0) page = 0;
    return (page: page, pages: pages);
  }

  /// Moves the "Scheduled · YouTube" card to another day. Same contract as
  /// [_gotoQueuePage]: the index is written back to its static so a shell
  /// rebuild does not drop the user to day one of a five-day plan.
  void _gotoYtScheduleDay(int day) {
    if (day == _ytScheduleDay) return;
    _ytScheduleDay = day;
    if (!widget.isSentinel) _savedYtScheduleDay = day;
    setState(() {});
  }

  void _gotoCompletedPage(int page) {
    if (page == _completedPage) return;
    _completedPage = page;
    if (!widget.isSentinel) _savedCompletedPage = page;
    setState(() {});
    _scrollToSection(_completedKey);
  }

  /// Scheduled YouTube jobs grouped by the day they are waiting for,
  /// soonest first. One group is one page of the schedule card.
  ///
  /// Jobs with no date at all fall into an "unknown" group rather than being
  /// dropped — a scheduled job without a date is still work the user has not
  /// been shown, and hiding it would be the same mistake as the old card's
  /// `take(5)`.
  List<MapEntry<String, List<UploadJob>>> _youtubeScheduleDays() {
    final byDay = <String, List<UploadJob>>{};
    for (final job in widget.scheduler.scheduledJobs) {
      if (!job.uploadedToYoutube) continue;
      final key = job.scheduledDate?.toIso8601String().substring(0, 10) ??
          'unscheduled';
      byDay.putIfAbsent(key, () => []).add(job);
    }
    final keys = byDay.keys.toList()..sort();
    return [for (final key in keys) MapEntry(key, byDay[key]!)];
  }

  /// The "Scheduled · YouTube" card: one calendar day on screen at a time,
  /// with that day's jobs and a day pager underneath. Renders nothing when
  /// nothing is planned, so a fully-sent queue does not carry an empty box.
  Widget _buildYoutubeScheduleCard() {
    final days = _youtubeScheduleDays();
    if (days.isEmpty) return const SizedBox.shrink();

    var day = _ytScheduleDay;
    if (day > days.length - 1) day = days.length - 1;
    if (day < 0) day = 0;
    // Written back: jobs get promoted to `pending` at midnight and rows get
    // swiped away, both of which shorten this list — a stale index would
    // then point at a day that no longer exists.
    if (day != _ytScheduleDay) {
      _ytScheduleDay = day;
      if (!widget.isSentinel) _savedYtScheduleDay = day;
    }

    final entry = days[day];
    final jobs = entry.value;
    final parsed = DateTime.tryParse(entry.key);
    final label = parsed != null
        ? DateFormat('EEE d MMM yyyy').format(parsed)
        : entry.key;

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.grey[900],
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.red.withValues(alpha: 0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.schedule, color: Colors.red, size: 18),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('Scheduled · YouTube',
                    style: TextStyle(color: Colors.grey, fontSize: 13)),
              ),
              Text('${jobs.length} on this day',
                  style: TextStyle(color: Colors.grey[500], fontSize: 11)),
            ],
          ),
          const SizedBox(height: 6),
          Text(label,
              style: TextStyle(
                  color: Colors.blueGrey[200],
                  fontSize: 12,
                  fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          ...jobs.map((job) => _buildJobTile(job)),
          const SizedBox(height: 4),
          Center(
            child: _pager(
              page: day,
              totalPages: days.length,
              onSelect: _gotoYtScheduleDay,
              label: 'Day ${day + 1} of ${days.length}',
            ),
          ),
        ],
      ),
    );
  }

  /// `« ‹ 1 2 … 149 150 › »` with the current page highlighted.
  ///
  /// The old control was a pair of chevrons and a label, which meant the
  /// last page of a 150-page queue could only be reached 149 times. First
  /// and last are always one tap away, and the numbers are a window around
  /// the current page with `…` for whatever falls outside it, so the row
  /// stays the same width whether the queue is 3 pages or 300.
  ///
  /// Wrapped in a horizontal scroller: at the extremes the row is six chips
  /// plus four buttons, which is wider than a phone once the ListView's
  /// padding is taken off, and an overflow here would be a red stripe
  /// across the queue rather than a nudge.
  Widget _pager({
    required int page,
    required int totalPages,
    required void Function(int) onSelect,
    required String label,
  }) {
    if (totalPages <= 1) return const SizedBox.shrink();
    final numbers = _pageNumbers(page, totalPages);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Center(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _pagerButton(
                  icon: Icons.first_page,
                  enabled: page > 0,
                  tooltip: 'First page',
                  onTap: () => onSelect(0),
                ),
                _pagerButton(
                  icon: Icons.chevron_left,
                  enabled: page > 0,
                  tooltip: 'Previous page',
                  onTap: () => onSelect(page - 1),
                ),
                for (final n in numbers)
                  n == null
                      ? Padding(
                          padding:
                              const EdgeInsets.symmetric(horizontal: 2),
                          child: Text('…',
                              style: TextStyle(
                                  color: Colors.grey[600], fontSize: 12)),
                        )
                      : _pageChip(n, page, onSelect),
                _pagerButton(
                  icon: Icons.chevron_right,
                  enabled: page < totalPages - 1,
                  tooltip: 'Next page',
                  onTap: () => onSelect(page + 1),
                ),
                _pagerButton(
                  icon: Icons.last_page,
                  enabled: page < totalPages - 1,
                  tooltip: 'Last page ($totalPages)',
                  onTap: () => onSelect(totalPages - 1),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(label,
            style: TextStyle(color: Colors.grey[500], fontSize: 11)),
      ],
    );
  }

  /// The visible page numbers: the current page ±2, always including 1 and
  /// the last, with a null standing for each `…` gap wider than one.
  List<int?> _pageNumbers(int page, int totalPages) {
    final wanted = <int>{1, totalPages, page + 1};
    for (var d = -2; d <= 2; d++) {
      final n = page + 1 + d;
      if (n >= 1 && n <= totalPages) wanted.add(n);
    }
    final sorted = wanted.toList()..sort();
    final out = <int?>[];
    for (var i = 0; i < sorted.length; i++) {
      if (i > 0 && sorted[i] - sorted[i - 1] > 1) out.add(null);
      out.add(sorted[i]);
    }
    return out;
  }

  Widget _pageChip(int number, int page, void Function(int) onSelect) {
    final current = number == page + 1;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 1),
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: current ? null : () => onSelect(number - 1),
        child: Container(
          padding:
              const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
          decoration: BoxDecoration(
            color: current ? Colors.green : Colors.grey[850],
            borderRadius: BorderRadius.circular(4),
            border:
                Border.all(color: current ? Colors.green : Colors.grey[800]!),
          ),
          child: Text('$number',
              style: TextStyle(
                  color: current ? Colors.white : Colors.grey[400],
                  fontSize: 11,
                  fontWeight: FontWeight.bold)),
        ),
      ),
    );
  }

  Widget _pagerButton({
    required IconData icon,
    required bool enabled,
    required String tooltip,
    required VoidCallback onTap,
  }) {
    return Tooltip(
      message: tooltip,
      child: IconButton(
        icon: Icon(icon, size: 18),
        color: enabled ? Colors.white70 : Colors.grey[800],
        padding: const EdgeInsets.symmetric(horizontal: 2),
        constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
        onPressed: enabled ? onTap : null,
      ),
    );
  }

  String _channelName(String channelId) {
    final c = widget.accountManager.channels.where((ch) => ch.id == channelId).firstOrNull;
    return c?.title ?? channelId;
  }

  /// The swipe only *offers* the delete; nothing leaves the queue until
  /// this says yes, so a stray flick cannot take a queued or finished
  /// upload — and the history behind the statistics — with it.
  Future<bool> _confirmRemove(UploadJob job) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: const Text('Remove from queue?',
            style: TextStyle(color: Colors.white)),
        content: Text(
          job.displayName,
          style: TextStyle(color: Colors.grey[400]),
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child:
                const Text('Remove', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Widget _buildJobTile(UploadJob job) {
    final dateFmt = DateFormat('MMM d, HH:mm');
    return Dismissible(
      key: Key(job.id),
      direction: DismissDirection.endToStart,
      background: Container(color: Colors.red, alignment: Alignment.centerRight, padding: const EdgeInsets.only(right: 16),
        child: const Icon(Icons.delete, color: Colors.white)),
      confirmDismiss: (_) => _confirmRemove(job),
      onDismissed: (_) => widget.scheduler.remove(job.id),
      child: Container(
        margin: const EdgeInsets.only(bottom: 6),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: Colors.grey[900],
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Icon(_statusIcon(job.status), color: _statusColor(job.status), size: 20),
            const SizedBox(width: 8),
            if (widget.scheduler.isOnYoutube(job))
              Container(
                margin: const EdgeInsets.only(right: 4),
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                decoration: BoxDecoration(color: Colors.red, borderRadius: BorderRadius.circular(3)),
                child: const Text('YT', style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold)),
              ),
            if (widget.scheduler.isOnTelegram(job))
              Container(
                margin: const EdgeInsets.only(right: 4),
                padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
                decoration: BoxDecoration(color: Colors.blue, borderRadius: BorderRadius.circular(3)),
                child: const Text('TG', style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold)),
              ),
            const SizedBox(width: 2),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(job.channelId.isNotEmpty ? _channelName(job.channelId) : job.displayName,
                      style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                      overflow: TextOverflow.ellipsis),
                  if (job.status == JobStatus.uploading && job.progress > 0)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: LinearProgressIndicator(value: job.progress, minHeight: 3,
                          backgroundColor: Colors.grey[800], color: Colors.blue),
                    ),
                  if (job.status == JobStatus.uploading && job.statusMessage != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(job.statusMessage!,
                          style: TextStyle(color: Colors.grey[400], fontSize: 10),
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                    ),
                  if (job.status == JobStatus.scheduled && job.scheduledDate != null)
                    Text('Scheduled: ${job.displayName}',
                        style: TextStyle(color: Colors.grey[500], fontSize: 11)),
                  if (job.status == JobStatus.completed && job.completedAt != null)
                    Text(job.displayName,
                        style: TextStyle(color: Colors.grey[500], fontSize: 11)),
                  if (job.status == JobStatus.failed && job.error != null)
                    Text('${job.displayName} - ${job.error}',
                        style: TextStyle(color: Colors.red[300], fontSize: 10),
                        maxLines: 5, overflow: TextOverflow.ellipsis),
                  if (job.status == JobStatus.pending)
                    Text(job.displayName,
                        style: TextStyle(color: Colors.grey[500], fontSize: 11)),
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (job.status == JobStatus.completed && job.completedAt != null)
              Text(dateFmt.format(job.completedAt!),
                  style: TextStyle(color: Colors.grey[500], fontSize: 11))
            else
              Text(_statusLabel(job.status),
                  style: TextStyle(color: _statusColor(job.status), fontSize: 11, fontWeight: FontWeight.w500)),
            if (job.status == JobStatus.failed)
              IconButton(
                icon: const Icon(Icons.refresh, size: 18),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                onPressed: () => widget.scheduler.retry(job.id),
              ),
            if (job.status == JobStatus.scheduled)
              IconButton(
                icon: const Icon(Icons.play_arrow, size: 18, color: Colors.green),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
                tooltip: 'Resume now (skip schedule)',
                onPressed: () {
                  widget.scheduler.resumePending(job.id);
                  _processNextIfNeeded();
                },
              ),
          ],
        ),
      ),
    );
  }
}

/// What [_resolveSource] hands back: a file that exists right now, and the
/// gallery asset it came from while that asset is still there.
///
/// The asset travels along because a retry after the copy vanished has to
/// re-export *the same* asset instead of looking it up again — and because
/// the Telegram path needs its dimensions, duration and thumbnail.
class _ResolvedSource {
  final AssetEntity? asset;
  final File file;

  const _ResolvedSource(this.asset, this.file);
}
