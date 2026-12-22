import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_app/services/media_cache.dart';

void main() {
  late Directory root;
  late MediaCache cache;

  /// A photo_manager export: written into one of its cache folders, aged so
  /// a sweep sees it as old enough to take.
  File export(String dirName, String name,
      {Duration age = const Duration(hours: 2)}) {
    final dir = Directory('${root.path}/$dirName')..createSync(recursive: true);
    final file = File('${dir.path}/$name')
      ..writeAsStringSync('0123456789');
    file.setLastModifiedSync(DateTime.now().subtract(age));
    return file;
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('media_cache_test');
    cache = MediaCache(base: root);
  });

  tearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });

  group('isManaged', () {
    test('recognises every folder photo_manager exports into', () {
      for (final name in MediaCache.cacheDirNames) {
        expect(cache.isManaged('/var/mobile/tmp/$name/thing.mp4'), isTrue,
            reason: '$name should be managed');
      }
    });

    test('leaves everything else alone', () {
      expect(cache.isManaged('/var/mobile/Documents/Telegram Downloads/a.mp4'),
          isFalse);
      expect(cache.isManaged('/var/mobile/tmp/keepalive_tone.wav'), isFalse);
      expect(cache.isManaged('relative.mp4'), isFalse);
      expect(cache.isManaged(''), isFalse);
    });
  });

  group('holders', () {
    test('a path stays held until every retain is released', () {
      const path = '/var/mobile/tmp/.video/clip.mp4';

      cache.retain(path);
      cache.retain(path);
      expect(cache.isHeld(path), isTrue);

      cache.release(path);
      expect(cache.isHeld(path), isTrue,
          reason: 'one holder is still reading it');
      cache.release(path);
      expect(cache.isHeld(path), isFalse);
    });

    test('holding is case-insensitive, the way the filesystem is not always',
        () {
      cache.retain('/var/mobile/tmp/.video/Clip.MP4');
      expect(cache.isHeld('/var/mobile/tmp/.video/clip.mp4'), isTrue);
    });
  });

  group('eager release', () {
    test('frees a finished upload\'s copy immediately, not ten minutes later',
        () async {
      // The live-queue contract: a slot that ends hands its bytes back
      // before the next job is claimed, so a night's backup never grows
      // one copy per upload.
      final copy = export('.video', 'finished.mp4',
          age: const Duration(seconds: 1));
      cache.retain(copy.path);

      await cache.release(copy.path, eager: true);

      expect(copy.existsSync(), isFalse,
          reason: 'the file is younger than minAge, so only the eager path '
              'could have taken it');
      expect(cache.isHeld(copy.path), isFalse);
    });

    test('leaves the copy alone while another reader still holds it',
        () async {
      final shared = export('.video', 'shared.mp4');
      cache.retain(shared.path); // a viewer on screen
      cache.retain(shared.path); // the upload that just finished

      await cache.release(shared.path, eager: true);

      expect(shared.existsSync(), isTrue,
          reason: 'the viewer is still reading it');
      expect(cache.isHeld(shared.path), isTrue);

      await cache.release(shared.path, eager: true);
      expect(shared.existsSync(), isFalse,
          reason: 'the last holder letting go is what frees the bytes');
    });

    test('never deletes the gallery\'s own file, which is not a copy',
        () async {
      // On Android photo_manager returns the real path — deleting that on
      // completion would destroy the user's video.
      final original =
          File('${root.path}/DCIM/Camera/IMG_0001.MP4')
            ..createSync(recursive: true)
            ..writeAsStringSync('the original');

      await cache.release(original.path, eager: true);

      expect(original.existsSync(), isTrue);
    });

    test('a plain release still leaves the file for the sweep to take',
        () async {
      final kept = export('.image', 'viewer-closed.jpg');

      await cache.release(kept.path);

      expect(kept.existsSync(), isTrue,
          reason: 'a page that re-reads it after a rebuild must still find '
              'it');
      await cache.sweep(minAge: Duration.zero);
      expect(kept.existsSync(), isFalse);
    });

    test('an already-reclaimed copy is not an error', () async {
      final gone = export('.video', 'ios-took-it.mp4');
      cache.retain(gone.path);
      gone.deleteSync(); // iOS got there first

      await expectLater(cache.release(gone.path, eager: true), completes);
      expect(cache.isHeld(gone.path), isFalse);
    });
  });

  group('sweep', () {
    test('removes stale copies nobody holds', () async {
      final stale = export('.video', 'old.mp4');
      final staleImage = export('flutter-images', 'old_exif.jpg');

      final reclaimed = await cache.sweep();

      expect(stale.existsSync(), isFalse);
      expect(staleImage.existsSync(), isFalse);
      expect(reclaimed, 20, reason: 'both 10-byte copies');
    });

    test('keeps a copy that somebody is reading', () async {
      final inUse = export('.video', 'uploading.mp4');
      export('.video', 'idle.mp4');
      cache.retain(inUse.path);

      await cache.sweep();

      expect(inUse.existsSync(), isTrue);
      expect(cache.isHeld(inUse.path), isTrue);
    });

    test('keeps a fresh copy, so a file just handed out survives', () async {
      final fresh = export('.image', 'just-made.jpg',
          age: const Duration(seconds: 1));

      await cache.sweep();

      expect(fresh.existsSync(), isTrue,
          reason: 'younger than minAge — its reader may not have retained '
              'it yet');
    });

    test('honours a zero age when asked to clean right now', () async {
      final fresh = export('.other', 'clear-me.bin',
          age: const Duration(seconds: 1));

      final reclaimed = await cache.sweep(minAge: Duration.zero);

      expect(fresh.existsSync(), isFalse);
      expect(reclaimed, greaterThan(0));
    });

    test('ignores folders that were never created', () async {
      expect(await cache.sweep(), 0);
    });

    test('runs one sweep at a time', () async {
      for (var i = 0; i < 20; i++) {
        export('.video', 'clip$i.mp4');
      }

      final results = await Future.wait([cache.sweep(), cache.sweep()]);

      expect(results.first, 200, reason: '20 copies of 10 bytes, once');
      expect(results.last, results.first,
          reason: 'the second caller must join the in-flight sweep rather '
              'than walk (and delete, and count) the same files again');
      expect(Directory('${root.path}/.video').listSync(), isEmpty);
    });
  });

  test('usage adds up what the managed folders currently hold', () async {
    export('.video', 'a.mp4');
    export('flutter-images', 'b_exif.jpg');
    export('.image', 'c.jpg');

    expect(await cache.usage(), 30);
  });
}
