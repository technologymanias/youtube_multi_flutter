import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'durable_store.dart';

/// What iCloud Shared Albums Sync remembers between runs.
///
/// This is **not** a second queue. Jobs, statuses, retries and concurrency all
/// belong to `UploadScheduler`; this blob only holds what the queue has no
/// slot for:
///
///  * **the upload ledger** — asset → album, written *only* after the poster
///    confirmed the photo is in the album. It is what makes duplicate
///    protection survive a "clear queue" and what makes the history
///    destination-aware.
///  * **manual classifications** — the user's decision for items with no
///    camera model.
///  * **the unclassified shelf** — items found so far that nobody has decided
///    about yet, with enough metadata to decide from.
///  * **the cursor and session snapshot** — where the next batch starts, so an
///    app kill or a restart resumes instead of starting over.
///  * **session history** — the start/end/success/failure record the Sync page
///    shows.
///
/// Stored through `DurableStore`, the same dual-store (secure + prefs mirror,
/// newest-wins by `savedAt`) the queue and the media index use — so this gets
/// the keychain-resilience work for free and adds no new persistence
/// machinery.
class PhotosSyncStore extends ChangeNotifier {
  static const String storageKey = 'photos_sync_v1';

  /// The app-wide instance.
  ///
  /// The queue's runner (`upload_queue_page._runSharedAlbumPost`) writes the
  /// ledger from inside the upload path, where threading a store reference
  /// through would mean touching both the real copy of the page and its
  /// sentinel twin for a value that is genuinely app-global — exactly the
  /// situation `MediaIndex.instance` and `MediaCache.instance` already solve
  /// the same way. The public constructor stays for tests, which construct
  /// their own store and never touch this one.
  static final PhotosSyncStore instance = PhotosSyncStore();

  PhotosSyncStore();

  /// How many session summaries the history keeps. Older ones fall off; the
  /// numbers are a report, not an audit log.
  static const int maxHistory = 50;

  /// How many unclassified items the shelf holds. A library where nothing has
  /// a camera model would otherwise grow this without bound.
  static const int maxUnclassified = 2000;

  final DurableStore _store = DurableStore();

  /// assetId → album id it was confirmed in.
  final Map<String, String> uploaded = {};

  /// assetId → `'iphone'` / `'others'`, set by the user.
  final Map<String, String> classifications = {};

  /// Items with no camera model, waiting for a decision.
  final List<UnclassifiedItem> unclassified = [];

  /// Page index inside the oldest-first library walk where the next batch
  /// starts. Persisted so a restart resumes at the last safe checkpoint.
  int cursor = 0;

  /// Items deliberately not queued: rows the queue refused as duplicates
  /// (already enqueued or already confirmed in the ledger) plus the failures
  /// the user pressed "Skip" on. Counted rather than dropped so Overall
  /// Progress can say where the difference between *eligible* and *uploaded*
  /// actually went, and persisted because a number that resets on every
  /// launch would make no sense in a run's report.
  int skipped = 0;

  PhotosSessionSnapshot session = PhotosSessionSnapshot.empty;

  final List<PhotosSessionSummary> history = [];

  bool loaded = false;
  bool writesBlocked = false;
  bool _savePending = false;

  /// assetIds the ledger knows about, for O(1) duplicate checks during a
  /// scan. Built on load, maintained on write.
  final Set<String> _uploadedIds = {};

  Future<void> load() async {
    final read = await _store.read(key: storageKey);
    if (read.unreadable) {
      // Nothing readable: refuse to save rather than overwrite whatever the
      // keychain was holding. The banner on the queue page already knows how
      // to talk about this.
      writesBlocked = true;
      loaded = true;
      notifyListeners();
      return;
    }
    final raw = read.value;
    if (raw != null) {
      try {
        final map = jsonDecode(raw) as Map<String, dynamic>;
        _decode(map);
      } catch (e) {
        debugPrint('[PhotosSync] state blob unreadable, starting fresh: $e');
        uploaded.clear();
        classifications.clear();
        unclassified.clear();
        history.clear();
      }
    }
    _rebuildIdSet();
    loaded = true;
    notifyListeners();
  }

  void _decode(Map<String, dynamic> map) {
    uploaded
      ..clear()
      ..addAll({
        for (final e in ((map['uploaded'] as Map?) ?? const {}).entries)
          if (e.key is String) e.key as String: '${e.value}',
      });
    classifications
      ..clear()
      ..addAll({
        for (final e in ((map['classifications'] as Map?) ?? const {}).entries)
          if (e.key is String) e.key as String: '${e.value}',
      });
    unclassified
      ..clear()
      ..addAll([
        for (final item in (map['unclassified'] as List?) ?? const [])
          if (item is Map)
            UnclassifiedItem.fromJson(Map<String, dynamic>.from(item)),
      ]);
    cursor = (map['cursor'] as num?)?.toInt() ?? 0;
    skipped = (map['skipped'] as num?)?.toInt() ?? 0;
    final rawSession = map['session'];
    session = rawSession is Map
        ? PhotosSessionSnapshot.fromJson(Map<String, dynamic>.from(rawSession))
        : PhotosSessionSnapshot.empty;
    history
      ..clear()
      ..addAll([
        for (final item in (map['history'] as List?) ?? const [])
          if (item is Map)
            PhotosSessionSummary.fromJson(Map<String, dynamic>.from(item)),
      ]);
  }

  void _rebuildIdSet() {
    _uploadedIds
      ..clear()
      ..addAll(uploaded.keys);
  }

  /// Whether [assetId] is already confirmed in *some* album.
  bool isUploaded(String assetId) => _uploadedIds.contains(assetId);

  /// Whether [assetId] is confirmed in [albumId] specifically — the
  /// destination-aware answer the stats and the skip check use.
  bool isUploadedTo(String assetId, String? albumId) {
    if (albumId == null) return _uploadedIds.contains(assetId);
    return uploaded[assetId] == albumId;
  }

  /// Records a confirmed post. Only ever called after the poster verified it.
  void markUploaded(String assetId, String albumId) {
    uploaded[assetId] = albumId;
    _uploadedIds.add(assetId);
    unclassified.removeWhere((u) => u.id == assetId);
    _notifyAndSave();
  }

  /// A post that was reported present but whose album no longer resolves is
  /// fair game again — the ledger must never block a retry that could work.
  void forgetUpload(String assetId) {
    if (uploaded.remove(assetId) != null) {
      _uploadedIds.remove(assetId);
      _notifyAndSave();
    }
  }

  void setClassification(String assetId, String destination) {
    classifications[assetId] = destination;
    unclassified.removeWhere((u) => u.id == assetId);
    _notifyAndSave();
  }

  /// One notify for a whole batch of verdicts — a scan classifies up to
  /// `batchSize` items at once and must not rebuild the page per item.
  void applyClassifications(Map<String, String> verdicts) {
    if (verdicts.isEmpty) return;
    classifications.addAll(verdicts);
    for (final id in verdicts.keys) {
      unclassified.removeWhere((u) => u.id == id);
    }
    _notifyAndSave();
  }

  /// One notify for a whole batch of shelf additions, same reason.
  void noteUnclassifiedAll(List<UnclassifiedItem> items) {
    if (items.isEmpty) return;
    for (final item in items) {
      final idx = unclassified.indexWhere((u) => u.id == item.id);
      if (idx >= 0) {
        unclassified[idx] = item;
      } else {
        unclassified.add(item);
      }
    }
    if (unclassified.length > maxUnclassified) {
      unclassified.removeRange(0, unclassified.length - maxUnclassified);
    }
    _notifyAndSave();
  }

  String? classificationOf(String assetId) => classifications[assetId];

  /// Adds an item to the unclassified shelf, replacing any earlier entry.
  void noteUnclassified(UnclassifiedItem item) {
    final idx = unclassified.indexWhere((u) => u.id == item.id);
    if (idx >= 0) {
      unclassified[idx] = item;
    } else {
      unclassified.add(item);
      if (unclassified.length > maxUnclassified) {
        unclassified.removeRange(0, unclassified.length - maxUnclassified);
      }
    }
    _notifyAndSave();
  }

  void setCursor(int value) {
    if (value == cursor) return;
    cursor = value < 0 ? 0 : value;
    _notifyAndSave();
  }

  /// Adds to the "not queued, on purpose" count. Batched by the caller the
  /// same way classifications and shelf entries are, so one window of
  /// refusals costs one notification.
  void noteSkipped(int count) {
    if (count <= 0) return;
    skipped += count;
    _notifyAndSave();
  }

  void setSession(PhotosSessionSnapshot value) {
    session = value;
    _notifyAndSave();
  }

  void addHistory(PhotosSessionSummary summary) {
    history.insert(0, summary);
    if (history.length > maxHistory) {
      history.removeRange(maxHistory, history.length);
    }
    _notifyAndSave();
  }

  /// Explicit "re-upload everything to the new album" — the only thing that
  /// empties the ledger, and only behind a user action. Changing an album
  /// selection on its own never does.
  Future<void> clearLedger() async {
    uploaded.clear();
    _uploadedIds.clear();
    cursor = 0;
    skipped = 0;
    session = PhotosSessionSnapshot.empty;
    _notifyAndSave();
  }

  /// Starts a fresh pass over the library without touching the ledger: the
  /// already-uploaded items are still skipped, the cursor goes back to zero.
  Future<void> resetProgress() async {
    cursor = 0;
    skipped = 0;
    session = PhotosSessionSnapshot.empty;
    _notifyAndSave();
  }

  void _notifyAndSave() {
    notifyListeners();
    _scheduleSave();
  }

  void _scheduleSave() {
    if (_savePending || writesBlocked) return;
    _savePending = true;
    Future<void>(() async {
      _savePending = false;
      await _save();
    });
  }

  Future<void> _save() async {
    if (writesBlocked) return;
    final payload = jsonEncode(<String, dynamic>{
      'savedAt': DateTime.now().toUtc().toIso8601String(),
      'uploaded': uploaded,
      'classifications': classifications,
      'unclassified': [for (final u in unclassified) u.toJson()],
      'cursor': cursor,
      'skipped': skipped,
      'session': session.toJson(),
      'history': [for (final h in history) h.toJson()],
    });
    final ok = await _store.write(key: storageKey, value: payload);
    if (!ok) {
      debugPrint('[PhotosSync] secure write failed; mirror holds the state');
    }
  }

  /// One shelf entry: enough metadata to decide without re-reading EXIF.
  Future<void> flush() => _save();
}

class UnclassifiedItem {
  const UnclassifiedItem({
    required this.id,
    required this.title,
    required this.createdAt,
    required this.isVideo,
    this.cameraMake = '',
    this.reason = 'no_camera_model',
  });

  final String id;
  final String title;
  final DateTime createdAt;
  final bool isVideo;
  final String cameraMake;

  /// Why it is here: `no_camera_model` (genuinely absent) or a read failure
  /// such as `no_metadata` / `asset_not_found`. Shown so the user knows
  /// whether this is a real gap or a transient one worth retrying.
  final String reason;

  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'createdAt': createdAt.toIso8601String(),
    'isVideo': isVideo,
    'cameraMake': cameraMake,
    'reason': reason,
  };

  factory UnclassifiedItem.fromJson(Map<String, dynamic> json) =>
      UnclassifiedItem(
        id: json['id'] as String? ?? '',
        title: json['title'] as String? ?? '',
        createdAt: json['createdAt'] != null
            ? DateTime.tryParse(json['createdAt'] as String) ?? DateTime(0)
            : DateTime(0),
        isVideo: json['isVideo'] as bool? ?? false,
        cameraMake: json['cameraMake'] as String? ?? '',
        reason: json['reason'] as String? ?? 'no_camera_model',
      );
}

/// Where the controller is, snapshotted so a restart can tell "it was mid-run"
/// from "nothing was happening".
class PhotosSessionSnapshot {
  const PhotosSessionSnapshot({
    required this.state,
    required this.batchNumber,
    required this.startedAt,
    required this.submittedInBatch,
    this.endedAt,
    this.lastError = '',
  });

  final String state; // idle | running | paused
  final int batchNumber;
  final DateTime? startedAt;
  final DateTime? endedAt;
  final int submittedInBatch;
  final String lastError;

  static const PhotosSessionSnapshot empty = PhotosSessionSnapshot(
    state: 'idle',
    batchNumber: 0,
    startedAt: null,
    submittedInBatch: 0,
  );

  bool get isRunning => state == 'running';
  bool get isPaused => state == 'paused';

  PhotosSessionSnapshot copyWith({
    String? state,
    int? batchNumber,
    DateTime? startedAt,
    DateTime? endedAt,
    int? submittedInBatch,
    String? lastError,
  }) => PhotosSessionSnapshot(
    state: state ?? this.state,
    batchNumber: batchNumber ?? this.batchNumber,
    startedAt: startedAt ?? this.startedAt,
    endedAt: endedAt ?? this.endedAt,
    submittedInBatch: submittedInBatch ?? this.submittedInBatch,
    lastError: lastError ?? this.lastError,
  );

  Map<String, dynamic> toJson() => {
    'state': state,
    'batchNumber': batchNumber,
    'startedAt': startedAt?.toIso8601String(),
    'endedAt': endedAt?.toIso8601String(),
    'submittedInBatch': submittedInBatch,
    'lastError': lastError,
  };

  factory PhotosSessionSnapshot.fromJson(Map<String, dynamic> json) =>
      PhotosSessionSnapshot(
        state: json['state'] as String? ?? 'idle',
        batchNumber: (json['batchNumber'] as num?)?.toInt() ?? 0,
        startedAt: json['startedAt'] != null
            ? DateTime.tryParse(json['startedAt'] as String)
            : null,
        endedAt: json['endedAt'] != null
            ? DateTime.tryParse(json['endedAt'] as String)
            : null,
        submittedInBatch: (json['submittedInBatch'] as num?)?.toInt() ?? 0,
        lastError: json['lastError'] as String? ?? '',
      );
}

/// One finished run, as the Sync History card reads it.
class PhotosSessionSummary {
  const PhotosSessionSummary({
    required this.startedAt,
    required this.endedAt,
    required this.processed,
    required this.succeeded,
    required this.failed,
    required this.batches,
    required this.batchSize,
  });

  final DateTime startedAt;
  final DateTime endedAt;
  final int processed;
  final int succeeded;
  final int failed;
  final int batches;
  final int batchSize;

  Map<String, dynamic> toJson() => {
    'startedAt': startedAt.toIso8601String(),
    'endedAt': endedAt.toIso8601String(),
    'processed': processed,
    'succeeded': succeeded,
    'failed': failed,
    'batches': batches,
    'batchSize': batchSize,
  };

  factory PhotosSessionSummary.fromJson(Map<String, dynamic> json) =>
      PhotosSessionSummary(
        startedAt:
            DateTime.tryParse(json['startedAt'] as String? ?? '') ?? DateTime(0),
        endedAt:
            DateTime.tryParse(json['endedAt'] as String? ?? '') ?? DateTime(0),
        processed: (json['processed'] as num?)?.toInt() ?? 0,
        succeeded: (json['succeeded'] as num?)?.toInt() ?? 0,
        failed: (json['failed'] as num?)?.toInt() ?? 0,
        batches: (json['batches'] as num?)?.toInt() ?? 0,
        batchSize: (json['batchSize'] as num?)?.toInt() ?? 0,
      );
}
