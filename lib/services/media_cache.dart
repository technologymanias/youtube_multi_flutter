import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Keeps the copies `photo_manager` makes of gallery media under control.
///
/// On iOS every `AssetEntity.file` materialises the asset as a **real file**
/// inside the app container's `tmp` — `.video`, `.image`, `.audio`, `.other`
/// for the per-type exports and `flutter-images` for the full-size JPEGs —
/// and nothing in the plugin ever deletes one. Two things follow, and they
/// are the same bug seen from two sides:
///
///  1. **The container grows by one copy per upload.** Measured on the
///     device this class exists for: 2.14 GB total, of which 2.13 GB was
///     222 files in `tmp/flutter-images` left behind by a single overnight
///     backup.
///  2. **iOS reclaims `tmp` when it likes** — under storage pressure, or
///     while the app is suspended. A copy that vanishes mid-run is what the
///     queue rows were reporting as `PathNotFoundException`.
///
/// The rules here are deliberately small:
///
///  * anything that is *reading* a copy [retain]s it for as long as it needs
///    it (an upload in flight, a viewer on screen);
///  * a slot that *finishes* — an upload that completed, failed or was paused
///    — hands its copy straight back with `release(eager: true)` and the bytes
///    are gone before the next job is claimed. That is what keeps the live
///    queue bounded to `concurrentUploads` copies on disk instead of one copy
///    per job all night (Google-Backup style: N in flight, free on completion,
///    next one in);
///  * [sweep] deletes managed copies nobody holds once they are older than
///    [minAge] — it runs at startup, on the queue page's heartbeat, and on
///    demand from the drawer, and is the backstop for the non-eager readers
///    (viewers) and for anything a process death left behind;
///  * everything else in the app just asks [isManaged] before touching a
///    path it did not create.
class MediaCache {
  /// [base] is injectable so tests can point the sweep at a scratch folder;
  /// production always uses the app container's `tmp`, which is exactly what
  /// `NSTemporaryDirectory()` hands photo_manager on iOS.
  MediaCache({Directory? base}) : _base = base ?? Directory.systemTemp;

  /// The app-wide instance. One set of holders, shared by every page: two
  /// copies of the queue page exist at once (the infinite-scroll sentinel)
  /// and both may be holding files.
  static final MediaCache instance = MediaCache();

  /// Sub-directories of `tmp` that photo_manager writes its exports into.
  /// Android does not use them (photo_manager returns the gallery's own path
  /// there, with no copy), so a sweep is a no-op on that platform.
  static const List<String> cacheDirNames = [
    '.video',
    '.image',
    '.audio',
    '.other',
    'flutter-images',
  ];

  /// How old an unused copy must be before a sweep removes it.
  ///
  /// Long enough that a file photo_manager *just* handed out can never be
  /// swept out from under the caller that asked for it, short enough that a
  /// backup running for hours does not accumulate a copy per upload until
  /// iOS does the cleaning for us — mid-upload.
  static const Duration minAge = Duration(minutes: 10);

  final Directory _base;

  /// Path (lower-cased) → how many holders it has.
  final Map<String, int> _holders = {};

  /// The single in-flight sweep, so the heartbeat, the drawer button and
  /// startup cannot stack three walks over the same folders.
  Future<int>? _sweeping;

  /// Whether the base folder has been logged once — the path is the thing
  /// to check when a sweep reports nothing to do.
  bool _loggedBase = false;

  static String _key(String path) => path.toLowerCase();

  /// Whether [path] is one of photo_manager's exports — i.e. a file this
  /// class is allowed to delete. Answered from the *parent* directory name,
  /// so it holds whatever prefix the platform reports.
  bool isManaged(String path) {
    if (path.isEmpty) return false;
    final normalized = path.replaceAll('\\', '/');
    final slash = normalized.lastIndexOf('/');
    if (slash <= 0) return false;
    final parent = normalized.substring(0, slash);
    final dirSlash = parent.lastIndexOf('/');
    final dir = dirSlash == -1 ? parent : parent.substring(dirSlash + 1);
    return cacheDirNames.contains(dir);
  }

  /// Registers [path] as in use. Idempotent per call — every retain must be
  /// paired with a [release], and the count is what stops a sweep.
  void retain(String path) {
    if (path.isEmpty) return;
    final key = _key(path);
    _holders[key] = (_holders[key] ?? 0) + 1;
  }

  /// Drops one [retain] on [path]. When the last holder lets go the file is
  /// left alone by default: it stays for [minAge] so a page that re-reads it
  /// after a rebuild still finds it, and the next [sweep] takes it. [eager]
  /// opts out of that grace period — see below.
  ///
  /// [eager] is the live-queue path: a slot that has *finished* with a copy
  /// wants the space back **now**, before the next job is claimed, rather
  /// than ten minutes later. The delete only happens when the last holder
  /// lets go, only for a copy this class owns ([isManaged] — never the
  /// gallery's own file, which is what photo_manager hands back on Android),
  /// and never for a path somebody else retained in the meantime.
  ///
  /// The returned future completes once that delete has actually happened,
  /// which is why the upload slot awaits it: the queue's next job is
  /// claimed only after the finished job's bytes are back on the device.
  /// Callers that do not care may ignore it.
  Future<void> release(String path, {bool eager = false}) async {
    if (path.isEmpty) return;
    final key = _key(path);
    final held = (_holders[key] ?? 0) - 1;
    if (held > 0) {
      _holders[key] = held;
      return;
    }
    _holders.remove(key);
    if (eager) await _deleteNow(path);
  }

  /// Deletes a finished copy straight away, unless somebody took it over in
  /// the meantime. Never throws: a file iOS already reclaimed, or one that
  /// vanished between the check and the unlink, is exactly what this is
  /// cleaning up after.
  Future<void> _deleteNow(String path) async {
    if (!isManaged(path)) return;
    if (_holders.containsKey(_key(path))) return;
    try {
      final file = File(path);
      if (!await file.exists()) return;
      // A viewer can have retained the same path in the meanwhile — it is
      // the same file photo_manager caches per asset, so the queue finishing
      // and a viewer opening are not as far apart as they look.
      if (_holders.containsKey(_key(path))) return;
      await file.delete();
      debugPrint('[MediaCache] freed a finished copy: '
          '${path.split('/').last}');
    } catch (_) {
      // Already gone, or not writable: the sweep is the backstop.
    }
  }

  /// Whether anything still holds [path].
  bool isHeld(String path) => _holders.containsKey(_key(path));

  /// Bytes currently sitting in the managed folders — the number the drawer
  /// shows, and the one a sweep is about to shrink.
  Future<int> usage() async {
    var total = 0;
    for (final dir in _managedDirs()) {
      try {
        await for (final entity in dir.list(followLinks: false)) {
          if (entity is! File) continue;
          total += (await entity.stat()).size;
        }
      } catch (_) {
        // Folder gone (never created, or already swept): nothing to count.
      }
    }
    return total;
  }

  /// Deletes every managed copy that nobody holds and that is older than
  /// [minAge], and returns the bytes reclaimed.
  ///
  /// Never throws: a folder that disappeared mid-walk or a file another
  /// holder grabbed between the check and the delete is simply skipped.
  Future<int> sweep({Duration minAge = MediaCache.minAge}) =>
      _sweeping ??= _sweep(minAge).whenComplete(() => _sweeping = null);

  Future<int> _sweep(Duration minAge) async {
    if (!_loggedBase) {
      _loggedBase = true;
      debugPrint('[MediaCache] gallery copies live under ${_base.path} '
          '(${cacheDirNames.join(', ')})');
    }
    final cutoff = DateTime.now().subtract(minAge);
    var reclaimed = 0;
    var removed = 0;
    for (final dir in _managedDirs()) {
      List<FileSystemEntity> entries;
      try {
        entries = await dir.list(followLinks: false).toList();
      } catch (_) {
        continue; // no such folder — the common case on Android
      }
      for (final entity in entries) {
        if (entity is! File) continue;
        FileStat stat;
        try {
          stat = await entity.stat();
        } catch (_) {
          continue;
        }
        if (stat.modified.isAfter(cutoff)) continue;
        if (isHeld(entity.path)) continue;
        try {
          await entity.delete();
          reclaimed += stat.size;
          removed++;
        } catch (_) {
          // Deleted by someone else, or not writable: not our problem.
        }
      }
    }
    if (removed > 0) {
      debugPrint('[MediaCache] reclaimed ${_mb(reclaimed)} MB from $removed '
          'stale gallery cop${removed == 1 ? 'y' : 'ies'}');
    }
    return reclaimed;
  }

  Iterable<Directory> _managedDirs() => [
        for (final name in cacheDirNames)
          // `Directory.systemTemp` comes from `TMPDIR`, which iOS sets with a
          // trailing slash — join without doubling it.
          Directory('${_base.path}${_base.path.endsWith('/') ? '' : '/'}$name'),
      ];

  static String _mb(int bytes) => (bytes / 1e6).toStringAsFixed(1);
}
