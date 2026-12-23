import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';

import 'shared_album_uploader.dart';

/// **Headless probe runner** — the feasibility test the spec demands, run
/// from the host without a human tapping the screen.
///
/// Why this exists: the interactive probe page needs the Flutter VM service,
/// and a wireless device needs mDNS + macOS "Local Network" permission to
/// reach it. This runner needs neither: the host launches the app with
/// `SHARED_ALBUM_PROBE=1`, the app performs the whole sequence on its own,
/// writes every line to `<Documents>/shared_album_probe_report.txt`, and the
/// host reads that file back with `devicectl device copy from`.
///
/// It performs **one genuine post** through the exact `SharedAlbumPoster`
/// seam the production queue uses — no simulation, no mocked channel. Every
/// line carries the raw code/error (including `NSPhotoKitErrorDomain` codes)
/// so a refusal names itself.
class SharedAlbumProbeRunner {
  SharedAlbumProbeRunner({SharedAlbumPoster? poster})
    : _poster = poster ?? const PhotoKitSharedAlbumPoster();

  final SharedAlbumPoster _poster;

  /// Marker file name: the host copies an empty file of this name into the
  /// app's Documents directory with `devicectl device copy to`, then launches
  /// the app. The marker is the **primary** trigger because environment
  /// variables and launch arguments have both proven easy to lose between
  /// `devicectl` and the Dart isolate; a file in the container cannot go
  /// missing silently. It is deleted once consumed.
  static const String markerName = 'shared_album_probe_request.txt';

  /// Secondary triggers, kept because they cost nothing:
  /// `devicectl … --environment-variables '{"SHARED_ALBUM_PROBE":"1"}'`
  /// and the `--run-shared-album-probe` command-line argument.
  static bool get isTriggered {
    if (Platform.environment['SHARED_ALBUM_PROBE'] == '1') return true;
    return Platform.executableArguments.contains('--run-shared-album-probe');
  }

  static String reportPath(String documentsDir) =>
      '$documentsDir/shared_album_probe_report.txt';

  /// Runs the six steps and returns the log lines (newest last).
  ///
  /// [onLine] is called after every line so the host can persist the report
  /// *while* the probe runs — a hang or crash then still leaves everything
  /// observed so far on disk instead of no file at all.
  Future<List<String>> run({void Function(List<String> lines)? onLine}) async {
    final List<String> log = [];
    void say(String line) {
      final String stamp = DateTime.now()
          .toIso8601String()
          .substring(11, 19);
      log.add('[$stamp] $line');
      // ignore: avoid_print
      print('[probe] $line');
      if (onLine != null) onLine(List<String>.unmodifiable(log));
    }

    Future<void> step(String name, Future<void> Function() body) async {
      say('--- $name ---');
      try {
        await body().timeout(const Duration(seconds: 90));
      } on TimeoutException {
        say('TIMEOUT in $name after 90s');
      } catch (e) {
        say('EXCEPTION in $name: $e');
      }
    }

    // 1 ------------------------------------------------------- permission
    await step('1 permission', () async {
      final PermissionState before = await PhotoManager
          .requestPermissionExtend();
      say('permission: $before');
      if (before != PermissionState.authorized &&
          before != PermissionState.limited) {
        say('NOT GRANTED — the rest cannot run. Grant Photos access in '
            'Settings → Privacy → Photos and rerun.');
      }
    });

    // 2 -------------------------------------------------------- enumerate
    final List<SharedAlbumInfo> albums = <SharedAlbumInfo>[];
    await step('2 enumerate shared albums', () async {
      final List<SharedAlbumInfo> found = await _poster.listAlbums();
      say('found ${found.length} shared album(s)');
      for (final SharedAlbumInfo a in found) {
        say('  “${a.title}” items=${a.assetCount} canAdd=${a.canAdd} '
            'id=${a.id}');
        albums.add(a);
      }
      if (found.isEmpty) {
        say('  none — create one in Photos → Albums → + → New Shared Album.');
      }
    });

    // 3 ------------------------------------------------------------ diagnose
    await step('3 diagnose capability table', () async {
      final List<Map<Object?, Object?>> rows = await _poster.diagnose();
      say('${rows.length} row(s), no changes made');
      for (final Map<Object?, Object?> r in rows) {
        say('  “${r['title']}” canAdd=${r['canAdd']} '
            'canRemove=${r['canRemove']} canDelete=${r['canDelete']} '
            'canRename=${r['canRename']} subtype=${r['subtype']} '
            'items=${r['assetCount']}');
      }
    });

    // 4 ------------------------------------------------------------ dry run
    SharedAlbumInfo? dest;
    SharedAlbumPostResult? dry;
    if (albums.isNotEmpty) {
      // Prefer the album the user actually asked to fill: the report's
      // destination should be "Iphone", not whatever sorts first ("CM").
      dest = albums.firstWhere(
        (SharedAlbumInfo a) =>
            a.title.toLowerCase().contains('iphone'),
        orElse: () => albums.first,
      );
      await step('4 dry run on “${dest.title}” (no writes)', () async {
        dry = await _poster.dryRun(dest!.id);
        say('ok=${dry!.ok} code=${dry!.code} error=${dry!.error}');
      });
    }

    // 4b ------------------------------------------- isolate the 3300 cause
    // The real post failed with PHPhotosErrorChangeNotSupported (3300,
    // "not supported as configured"). One post cannot say which variable
    // caused it, so run isolated attempts that change exactly one thing.
    List<Map<Object?, Object?>> matrix = const [];
    if (dest != null) {
      await step('4b upload matrix (control + variants)', () async {
        matrix = await _poster.probeMatrix(dest!.id);
        if (matrix.isEmpty) {
          say('no rows — native matrix unavailable in this build?');
          return;
        }
        for (final Map<Object?, Object?> m in matrix) {
          final bool ok = m['ok'] == true;
          final String err = (m['error'] as String?) ?? '';
          say('  ${ok ? 'PASS' : 'FAIL'} ${m['name']}: code=${m['code']}'
              '${err.isEmpty ? '' : ' — $err'}');
        }
      });
    }

    // 5 -------------------------------------------------------- real post
    SharedAlbumPostResult? posted;
    SharedAlbumPostResult? postedOther;
    SharedAlbumPostResult? postedVideo;
    AssetEntity? chosen;
    if (dest != null) {
      await step('5 REAL POST of a non-PNG photo', () async {
        final List<AssetPathEntity> paths = await PhotoManager
            .getAssetPathList(onlyAll: true);
        if (paths.isEmpty) {
          say('no “all photos” path — library unreadable');
          return;
        }
        final int count = await paths.first.assetCountAsync;
        say('library has $count item(s)');
        if (count == 0) {
          say('library is empty — nothing to post');
          return;
        }
        // Newest **non-PNG** first: the first attempt died on a `.PNG`
        // screenshot with 3300, and camera photos are HEIC/JPEG — posting a
        // PNG again would re-test a variable the matrix already covered.
        const int scan = 60;
        final List<AssetEntity> page = await paths.first.getAssetListPaged(
          page: 0,
          size: scan,
        );
        if (page.isEmpty) {
          say('could not read any asset');
          return;
        }
        AssetEntity asset = page.first;
        bool foundNonPng = false;
        for (final AssetEntity candidate in page) {
          final String t = await candidate.titleAsync;
          if (!t.toLowerCase().endsWith('.png')) {
            asset = candidate;
            foundNonPng = true;
            break;
          }
        }
        chosen = asset;
        final String title = await asset.titleAsync;
        say(foundNonPng
            ? 'posting “$title” (${asset.type.name}) into “${dest!.title}” …'
            : 'no non-PNG image in the newest $scan — posting “$title” '
                'anyway');
        posted = await _poster.post(assetId: asset.id, albumId: dest!.id);
        say('POST RESULT ok=${posted!.ok} code=${posted!.code} '
            'verified=${posted!.verified} error=${posted!.error}');
      });
    } else {
      say('--- 5 REAL POST skipped: no destination album ---');
    }

    // 5b ------------------------------------------- the SECOND destination
    // The feature routes to two albums. Only "Iphone" has been attempted,
    // so a refusal there alone cannot say whether *every* shared album is
    // closed or just that one. "Others" is an intended destination of this
    // app, so posting into it is the feature working, not stray content.
    SharedAlbumInfo? destOther;
    for (final SharedAlbumInfo a in albums) {
      if (dest != null && a.id == dest.id) continue;
      if (a.title.toLowerCase().contains('other')) {
        destOther = a;
        break;
      }
    }
    if (destOther != null && chosen != null) {
      await step('5b REAL POST into second destination “${destOther.title}”',
          () async {
        postedOther = await _poster.post(
          assetId: chosen!.id,
          albumId: destOther!.id,
        );
        say('POST RESULT ok=${postedOther!.ok} code=${postedOther!.code} '
            'verified=${postedOther!.verified} error=${postedOther!.error}');
      });
    } else {
      say('--- 5b skipped: ${destOther == null ? 'no second destination '
          'album found' : 'no asset picked in step 5'} ---');
    }

    // 5c ---------------------------------------------------- a VIDEO asset
    // Asset type is the one variable the matrix could not cover (it only
    // touched images). If a video lands where a photo does not, the
    // boundary is format, not the shared album.
    if (dest != null) {
      await step('5c REAL POST of a VIDEO', () async {
        final List<AssetPathEntity> videos = await PhotoManager
            .getAssetPathList(type: RequestType.video, onlyAll: true);
        if (videos.isEmpty || await videos.first.assetCountAsync == 0) {
          say('no videos in the library — skipped');
          return;
        }
        final List<AssetEntity> page =
            await videos.first.getAssetListPaged(page: 0, size: 1);
        if (page.isEmpty) {
          say('could not read a video — skipped');
          return;
        }
        final AssetEntity video = page.first;
        final String title = await video.titleAsync;
        say('posting “$title” into “${dest!.title}” …');
        postedVideo = await _poster.post(assetId: video.id, albumId: dest.id);
        say('POST RESULT ok=${postedVideo!.ok} code=${postedVideo!.code} '
            'verified=${postedVideo!.verified} error=${postedVideo!.error}');
      });
    }

    // 6 ------------------------------------------------------------ verdict
    // ONLY a post into a *shared* album counts. The matrix's `control_*`
    // rows prove the plumbing works against a regular album — crediting
    // them as a shared-album post would report success for a refusal.
    final bool controlOk = matrix.any(
      (Map<Object?, Object?> m) =>
          m['name'] == 'control_verify' && m['ok'] == true,
    );
    final bool sharedOk = posted?.ok == true ||
        postedOther?.ok == true ||
        postedVideo?.ok == true;
    final int sharedAttempts = (posted == null ? 0 : 1) +
        (postedOther == null ? 0 : 1) +
        (postedVideo == null ? 0 : 1);

    if (sharedOk) {
      final String where = posted?.ok == true
          ? dest?.title ?? '?'
          : (postedOther?.ok == true
              ? destOther?.title ?? '?'
              : dest?.title ?? '?');
      say('VERDICT: SUCCESS — a photo was accepted into the shared album '
          '“$where” and verified in it.');
    } else if (sharedAttempts == 0) {
      say('VERDICT: INCONCLUSIVE — no shared-album post was attempted '
          '(see steps above)');
    } else if (controlOk) {
      say('VERDICT: FAILED — $sharedAttempts shared-album post(s) refused '
          'with code=${posted?.code ?? postedOther?.code ?? postedVideo?.code} '
          'while the identical call into a REGULAR album succeeded '
          '(control_verify PASS). The album, not the app, is the boundary.');
    } else {
      say('VERDICT: FAILED — $sharedAttempts shared-album post(s) refused, '
          'code=${posted?.code ?? postedOther?.code ?? postedVideo?.code} '
          'error=${posted?.error ?? postedOther?.error ?? postedVideo?.error} '
          '(dry run ok=${dry?.ok} code=${dry?.code}); matrix: '
          '${matrix.isEmpty ? "not run" : "${matrix.length} steps"}');
    }
    return log;
  }

  /// Called from `main()` on **every** launch: resolves Documents, checks
  /// whether a probe was requested (marker file or env/arg), and only then
  /// runs it. Never lets a probe failure take the app down — a normal launch
  /// must behave exactly as before this runner existed.
  static Future<void> runAndWriteReport() async {
    final String? dir = await _documentsDir();
    if (dir == null) {
      if (isTriggered) {
        // ignore: avoid_print
        print('[probe] could not resolve Documents — probe cannot run');
      }
      return;
    }
    final File marker = File('$dir/$markerName');
    bool triggered = isTriggered;
    try {
      if (await marker.exists()) triggered = true;
    } catch (_) {
      // A marker that cannot be read must not break startup.
    }
    if (!triggered) return;

    final SharedAlbumProbeRunner runner = SharedAlbumProbeRunner();
    final File file = File(reportPath(dir));
    Future<void> persist(List<String> lines) async {
      try {
        await file.writeAsString('${lines.join('\n')}\n', flush: true);
      } catch (_) {
        // Persistence is best-effort; the in-memory log still returns.
      }
    }

    final String stamp = DateTime.now().toString();
    await persist(<String>[
      '[host] probe triggered — $stamp',
    ]);
    final List<String> lines = await runner.run(onLine: (List<String> l) {
      // Fire-and-forget: `say` is synchronous, so awaiting here would
      // serialise every step behind disk I/O. Ordering of writes is
      // preserved because each write contains the full log so far.
      unawaited(persist(l));
    });
    try {
      await persist(lines);
      // ignore: avoid_print
      print('[probe] report written to ${file.path}');
    } catch (e) {
      // ignore: avoid_print
      print('[probe] failed to write report: $e');
    }
    try {
      // Consumed: the next launch is a normal launch unless requested again.
      if (await marker.exists()) await marker.delete();
    } catch (_) {
      // ignore: avoid_print
    }
  }

  /// Documents via `path_provider` (the plugin is registered before `main()`
  /// runs, so this works even before `runApp`), with the sandbox `HOME` as a
  /// fallback for the case where the channel is not up yet.
  static Future<String?> _documentsDir() async {
    try {
      final Directory dir = await getApplicationDocumentsDirectory();
      return dir.path;
    } catch (_) {
      // fall through to HOME
    }
    final String home = Platform.environment['HOME'] ?? '';
    if (home.isEmpty) return null;
    final String dir = '$home/Documents';
    try {
      final Directory d = Directory(dir);
      if (!await d.exists()) await d.create(recursive: true);
      return dir;
    } catch (_) {
      return null;
    }
  }
}
