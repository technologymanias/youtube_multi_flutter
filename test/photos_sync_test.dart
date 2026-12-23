import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_app/services/photos_scanner.dart';
import 'package:flutter_app/services/photos_sync_controller.dart';
import 'package:flutter_app/services/photos_sync_settings.dart';
import 'package:flutter_app/services/photos_sync_store.dart';
import 'package:flutter_app/services/shared_album_uploader.dart';
import 'package:flutter_app/services/upload_scheduler.dart';

/// iCloud Shared Albums Sync.
///
/// The rules worth pinning down are the ones a refactor could break without
/// anything looking wrong: the three-way classification split, the queue
/// round trip of the photos payload, per-destination duplicate protection,
/// and a ledger that only ever records a *confirmed* post.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, String> vault;

  setUp(() {
    vault = <String, String>{};
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(vault);
    SharedPreferences.setMockInitialValues({});
  });

  /// Lets the store's coalesced save land in the vault before asserting on
  /// it — same trick as the scheduler tests.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 30));

  group('classification', () {
    test('a camera model containing iPhone routes to the iPhone album', () {
      expect(PhotosLibraryScanner.classifyCameraModel('iPhone 15 Pro Max'),
          PhotosDestination.iphone);
      expect(
          PhotosLibraryScanner.classifyCameraModel('iphone'), PhotosDestination.iphone);
      // Case-insensitive and substring-based, per the specification.
      expect(PhotosLibraryScanner.classifyCameraModel('MyIPHONE camera'),
          PhotosDestination.iphone);
    });

    test('a non-empty model without iPhone routes to Others', () {
      expect(PhotosLibraryScanner.classifyCameraModel('Pixel 8 Pro'),
          PhotosDestination.others);
      expect(PhotosLibraryScanner.classifyCameraModel('Canon EOS 5D'),
          PhotosDestination.others);
      expect(PhotosLibraryScanner.classifyCameraModel('Galaxy S24'),
          PhotosDestination.others);
    });

    test('a missing or empty model is Unclassified, never Others', () {
      expect(PhotosLibraryScanner.classifyCameraModel(null),
          PhotosDestination.unclassified);
      expect(PhotosLibraryScanner.classifyCameraModel(''),
          PhotosDestination.unclassified);
    });

    test('only a genuinely absent model is a permanent gap', () {
      expect(const CameraMetadata.failed('no_metadata').isPermanentGap, isTrue);
      expect(const CameraMetadata.failed('asset_not_found').isPermanentGap,
          isTrue);
      expect(
          const CameraMetadata.failed('metadata_read_failed').isPermanentGap,
          isFalse);
      expect(const CameraMetadata.failed('not_authorized').isPermanentGap,
          isFalse);
      expect(
          const CameraMetadata.ok(make: '', model: '').isPermanentGap, isFalse);
    });

    test('an ok reading with no model still counts as no model', () {
      // The native reader answers `ok` for a JPEG with no EXIF at all; that
      // must route exactly like a failed read that said "no_metadata".
      const meta = CameraMetadata.ok(make: '', model: '');
      expect(meta.hasModel, isFalse);
      expect(PhotosLibraryScanner.classifyCameraModel(meta.model),
          PhotosDestination.unclassified);

      const withModel = CameraMetadata.ok(make: 'Apple', model: 'iPhone 15');
      expect(withModel.hasModel, isTrue);
      expect(PhotosLibraryScanner.classifyCameraModel(withModel.model),
          PhotosDestination.iphone);
    });
  });

  group('queue integration', () {
    Map<String, String> photosRow(String assetId, {String batch = '1'}) => {
          'assetId': assetId,
          'title': '$assetId.jpg',
          'photosAlbumId': 'album-iphone',
          'photosAlbumName': 'Iphone',
          'photosCameraModel': 'iPhone 15',
          'photosBatchId': 'photos-$batch',
          'photosOperation': 'shared_album_upload',
          'photosIsVideo': 'false',
          'photosCreatedAt': '2020-01-01T00:00:00.000',
        };

    Future<UploadScheduler> schedulerWithPhotos(List<String> assetIds) async {
      final scheduler = UploadScheduler();
      await scheduler.addJobs(
        [for (final id in assetIds) photosRow(id)],
        '',
        '',
        destination: UploadDestination.sharedAlbum,
      );
      return scheduler;
    }

    test('the photos payload survives a JSON round trip', () async {
      final scheduler = await schedulerWithPhotos(['a1']);
      final job = scheduler.sharedAlbumJobs.single;

      expect(job.destination, UploadDestination.sharedAlbum);
      expect(job.isSharedAlbumJob, isTrue);
      expect(job.photosAlbumId, 'album-iphone');
      expect(job.photosAlbumName, 'Iphone');
      expect(job.photosCameraModel, 'iPhone 15');
      expect(job.photosBatchId, 'photos-1');
      expect(job.photosOperation, 'shared_album_upload');
      expect(job.photosIsVideo, isFalse);
      expect(job.photosCreatedAt, '2020-01-01T00:00:00.000');

      final revived = UploadJob.fromJson(job.toJson());
      expect(revived.photosAlbumId, 'album-iphone');
      expect(revived.photosBatchId, 'photos-1');
      expect(revived.isSharedAlbumJob, isTrue);

      // And a job written *before* this feature still loads: every new
      // field is null-defaulted, so an old blob needs no migration.
      final legacyJson = job.toJson()
        ..remove('photosAlbumId')
        ..remove('photosAlbumName')
        ..remove('photosCameraModel')
        ..remove('photosBatchId')
        ..remove('photosOperation')
        ..remove('photosIsVideo')
        ..remove('photosCreatedAt');
      final legacy = UploadJob.fromJson(legacyJson);
      expect(legacy.photosAlbumId, isNull);
      expect(legacy.photosBatchId, isNull);
      expect(legacy.isSharedAlbumJob, isTrue);
    });

    test('the destination enum still decodes every older value', () {
      // `UploadDestination` persists by index. Appending `sharedAlbum` must
      // not move the three values jobs on disk already carry.
      expect(UploadDestination.youtube.index, 0);
      expect(UploadDestination.telegram.index, 1);
      expect(UploadDestination.both.index, 2);
      expect(UploadDestination.sharedAlbum.index, 3);
      expect(UploadDestination.values.length, 4);
    });

    test('a photos job belongs to neither the YouTube nor Telegram side',
        () async {
      final scheduler = await schedulerWithPhotos(['a1']);
      final job = scheduler.sharedAlbumJobs.single;

      // This is what keeps the YouTube day quota, MasterSync and the Stats
      // filters untouched by photos work.
      expect(job.uploadedToYoutube, isFalse);
      expect(job.uploadedToTelegram, isFalse);
      expect(scheduler.isOnYoutube(job), isFalse);
      expect(scheduler.isOnTelegram(job), isFalse);
    });

    test('the same asset is never queued twice for the shared album',
        () async {
      final scheduler = await schedulerWithPhotos(['a1', 'a2']);
      expect(scheduler.sharedAlbumJobs, hasLength(2));

      final again = await scheduler.addJobs(
        [
          photosRow('a1'),
          photosRow('a3'),
        ],
        '',
        '',
        destination: UploadDestination.sharedAlbum,
      );

      // 'a1' is refused as already queued; 'a3' is new.
      expect(again, ['a3']);
      expect(scheduler.sharedAlbumJobs, hasLength(3));
    });

    test('a photos job does not block the same asset going to Telegram',
        () async {
      final scheduler = await schedulerWithPhotos(['a1']);
      expect(scheduler.sharedAlbumJobs, hasLength(1));

      // Coverage is per side: the media index has no shared-album verdict,
      // so a photos job must never be read as "already on Telegram".
      final added = await scheduler.addJobs(
        [photosRow('a1')],
        'channel',
        'someone@example.com',
        destination: UploadDestination.telegram,
      );

      expect(added, ['a1']);
      expect(scheduler.sharedAlbumJobs, hasLength(1));
      expect(
        scheduler.jobs
            .where((j) => j.destination == UploadDestination.telegram),
        hasLength(1),
      );
    });

    test('photos jobs go straight to pending with no YouTube day scheduling',
        () async {
      final scheduler = await schedulerWithPhotos(['a1', 'a2', 'a3']);
      expect(scheduler.jobs.every((j) => j.status == JobStatus.pending), isTrue);
      expect(scheduler.scheduledJobs, isEmpty);
      expect(scheduler.sharedAlbumBatch('photos-1'), hasLength(3));
      expect(scheduler.sharedAlbumBatchUnfinished('photos-1'), isTrue);
      expect(scheduler.sharedAlbumBatch('photos-99'), isEmpty);
    });

    test('a batch is finished once every job is terminal, failures included',
        () async {
      final scheduler = await schedulerWithPhotos(['a1', 'a2']);
      final jobs = scheduler.sharedAlbumBatch('photos-1');

      expect(scheduler.sharedAlbumBatchUnfinished('photos-1'), isTrue);

      await scheduler.markCompleted(jobs[0].id);
      expect(scheduler.sharedAlbumBatchUnfinished('photos-1'), isTrue);

      // `failed` is terminal too — a batch must never wait forever on a job
      // that is not going to succeed by itself.
      await scheduler.markFailed(jobs[1].id, 'album vanished');
      expect(scheduler.sharedAlbumBatchUnfinished('photos-1'), isFalse);
      expect(scheduler.sharedAlbumBatch('photos-1'), hasLength(2));
    });

    test('a second batch is tracked separately from the first', () async {
      final scheduler = await schedulerWithPhotos(['a1']);
      await scheduler.addJobs(
        [photosRow('b1', batch: '2')],
        '',
        '',
        destination: UploadDestination.sharedAlbum,
      );

      expect(scheduler.sharedAlbumBatch('photos-1'), hasLength(1));
      expect(scheduler.sharedAlbumBatch('photos-2'), hasLength(1));
      expect(scheduler.sharedAlbumBatch('photos-1').single.assetId, 'a1');
      expect(scheduler.sharedAlbumBatch('photos-2').single.assetId, 'b1');
    });
  });

  group('store', () {
    test('the ledger records a confirmed post and survives a reload',
        () async {
      final store = PhotosSyncStore();
      await store.load();

      store.markUploaded('a1', 'album-iphone');
      store.markUploaded('a2', 'album-others');
      await store.flush();

      expect(store.isUploaded('a1'), isTrue);
      expect(store.isUploadedTo('a1', 'album-iphone'), isTrue);
      // Destination-aware: confirmed in one album is not confirmed in the
      // other.
      expect(store.isUploadedTo('a1', 'album-others'), isFalse);
      expect(store.isUploadedTo('a2', 'album-iphone'), isFalse);

      final reloaded = PhotosSyncStore();
      await reloaded.load();
      expect(reloaded.isUploaded('a1'), isTrue);
      expect(reloaded.isUploadedTo('a2', 'album-others'), isTrue);
      expect(reloaded.isUploadedTo('a1', 'album-others'), isFalse);
    });

    test('a ledger entry can be withdrawn when its album is gone', () async {
      final store = PhotosSyncStore();
      await store.load();

      store.markUploaded('a1', 'album-iphone');
      expect(store.isUploaded('a1'), isTrue);

      // The album was deleted, so the old confirmation must stop blocking a
      // retry that could actually work.
      store.forgetUpload('a1');
      expect(store.isUploaded('a1'), isFalse);
    });

    test('a resync clears the ledger but keeps the manual decisions',
        () async {
      final store = PhotosSyncStore();
      await store.load();

      store.markUploaded('a1', 'album-iphone');
      store.setClassification('a9', 'iphone');
      store.setCursor(40);

      await store.clearLedger();

      expect(store.isUploaded('a1'), isFalse);
      expect(store.cursor, 0);
      // Manual classifications are a user decision, not progress — an
      // explicit resync must not throw them away.
      expect(store.classificationOf('a9'), 'iphone');
    });

    test('the cursor and session snapshot survive a reload', () async {
      final store = PhotosSyncStore();
      await store.load();

      store.setCursor(120);
      store.setSession(const PhotosSessionSnapshot(
        state: 'paused',
        batchNumber: 6,
        startedAt: null,
        submittedInBatch: 20,
      ));
      await store.flush();

      final reloaded = PhotosSyncStore();
      await reloaded.load();
      expect(reloaded.cursor, 120);
      expect(reloaded.session.state, 'paused');
      expect(reloaded.session.batchNumber, 6);
      expect(reloaded.session.submittedInBatch, 20);
    });

    test('the unclassified shelf holds an item until it is decided', () async {
      final store = PhotosSyncStore();
      await store.load();

      store.noteUnclassifiedAll([
        UnclassifiedItem(
          id: 'a1',
          title: 'scan_0001.jpg',
          createdAt: DateTime(0),
          isVideo: false,
          reason: 'no_camera_model',
        ),
      ]);
      expect(store.unclassified, hasLength(1));
      expect(store.unclassified.single.reason, 'no_camera_model');

      // Assigning it removes it from the shelf — the shelf is a waiting
      // list, not an archive.
      store.setClassification('a1', 'iphone');
      expect(store.unclassified, isEmpty);
      expect(store.classificationOf('a1'), 'iphone');
    });

    test('re-reading an item replaces the shelf entry rather than doubling it',
        () async {
      final store = PhotosSyncStore();
      await store.load();

      store.noteUnclassifiedAll([
        UnclassifiedItem(
            id: 'a1', title: 'x.jpg', createdAt: DateTime(0), isVideo: false),
      ]);
      store.noteUnclassifiedAll([
        UnclassifiedItem(
            id: 'a1',
            title: 'x.jpg',
            createdAt: DateTime(0),
            isVideo: false,
            reason: 'metadata_read_failed'),
      ]);

      expect(store.unclassified, hasLength(1));
      expect(store.unclassified.single.reason, 'metadata_read_failed');
    });

    test('history keeps the most recent runs and drops the oldest', () async {
      final store = PhotosSyncStore();
      await store.load();

      final now = DateTime.now();
      for (var i = 0; i < PhotosSyncStore.maxHistory + 10; i++) {
        store.addHistory(PhotosSessionSummary(
          startedAt: now,
          endedAt: now,
          processed: i,
          succeeded: i,
          failed: 0,
          batches: 1,
          batchSize: 20,
        ));
      }
      await store.flush();

      expect(store.history, hasLength(PhotosSyncStore.maxHistory));
      // Newest first: the row at the top is the last one added.
      expect(store.history.first.processed, PhotosSyncStore.maxHistory + 9);

      final reloaded = PhotosSyncStore();
      await reloaded.load();
      expect(reloaded.history, hasLength(PhotosSyncStore.maxHistory));
    });

    test('a fresh store with nothing stored reads as empty, not as broken',
        () async {
      final store = PhotosSyncStore();
      await store.load();

      expect(store.loaded, isTrue);
      expect(store.writesBlocked, isFalse);
      expect(store.uploaded, isEmpty);
      expect(store.unclassified, isEmpty);
      expect(store.cursor, 0);
      expect(store.session.state, 'idle');
      expect(store.history, isEmpty);
    });
  });

  group('settings', () {
    test('the documented defaults are what a fresh install gets', () async {
      final settings = PhotosSyncSettings();
      await settings.load();

      expect(settings.batchSize, 20);
      expect(settings.autoSync, isTrue);
      expect(settings.autoContinue, isTrue);
      expect(settings.sortOldestFirst, isTrue);
      expect(settings.includePhotos, isTrue);
      expect(settings.includeVideos, isTrue);
      expect(settings.skipUploaded, isTrue);
      expect(settings.retryFailed, isTrue);
      expect(settings.destinationsReady, isFalse);
      expect(PhotosSyncSettings.suggestedIphoneAlbumName, 'Iphone');
      expect(PhotosSyncSettings.suggestedOthersAlbumName, 'Others');
    });

    test('a chosen batch size is one of the five offered values', () async {
      final settings = PhotosSyncSettings();
      await settings.load();

      expect(PhotosSyncSettings.batchSizes, [10, 20, 30, 50, 100]);

      await settings.setBatchSize(50);
      expect(settings.batchSize, 50);

      // A value outside the offered set is refused rather than stored —
      // the control can only ever produce one of the five.
      await settings.setBatchSize(37);
      expect(settings.batchSize, 50);

      final reloaded = PhotosSyncSettings();
      await reloaded.load();
      expect(reloaded.batchSize, 50);
    });

    test('a stored batch size outside the offered set falls back to 20',
        () async {
      SharedPreferences.setMockInitialValues({'photos_sync_batch_size': 7});
      final settings = PhotosSyncSettings();
      await settings.load();
      expect(settings.batchSize, 20);
    });

    test('both albums must be configured before a sync may start', () async {
      final settings = PhotosSyncSettings();
      await settings.load();

      await settings.setIphoneAlbum('id-1', 'Iphone');
      expect(settings.destinationsReady, isFalse);

      await settings.setOthersAlbum('id-2', 'Others');
      expect(settings.destinationsReady, isTrue);
      expect(settings.albumIdFor(true), 'id-1');
      expect(settings.albumIdFor(false), 'id-2');
      expect(settings.albumNameFor(true), 'Iphone');
      expect(settings.albumNameFor(false), 'Others');

      final reloaded = PhotosSyncSettings();
      await reloaded.load();
      expect(reloaded.iphoneAlbumId, 'id-1');
      expect(reloaded.othersAlbumName, 'Others');
      expect(reloaded.destinationsReady, isTrue);
    });

    test('an unconfigured album answers null rather than a dead id', () async {
      final settings = PhotosSyncSettings();
      await settings.load();

      expect(settings.albumIdFor(true), isNull);
      expect(settings.albumIdFor(false), isNull);
      // The display name still offers the suggested one, so the card reads
      // "Iphone" instead of an empty line.
      expect(settings.albumNameFor(true), 'Iphone');
      expect(settings.albumNameFor(false), 'Others');
    });

    test('toggles persist individually', () async {
      final settings = PhotosSyncSettings();
      await settings.load();

      await settings.setAutoSync(false);
      await settings.setIncludeVideos(false);
      await settings.setSkipUploaded(false);

      final reloaded = PhotosSyncSettings();
      await reloaded.load();
      expect(reloaded.autoSync, isFalse);
      expect(reloaded.includeVideos, isFalse);
      expect(reloaded.skipUploaded, isFalse);
      // Untouched switches keep their defaults.
      expect(reloaded.autoContinue, isTrue);
      expect(reloaded.includePhotos, isTrue);
      expect(reloaded.retryFailed, isTrue);
    });
  });

  group('queue row shape', () {
    test('every field the payload requires is carried on the row', () {
      final row = ScannedItem(
        asset: AssetEntity(id: 'asset-9', typeInt: 1, width: 100, height: 100),
        title: 'IMG_0001.jpg',
        isVideo: false,
        destination: PhotosDestination.iphone,
        cameraModel: 'iPhone 15 Pro',
        albumId: 'album-iphone',
        albumName: 'Iphone',
        createdAt: DateTime.utc(2020, 1, 1),
      ).toQueueRow(batchNumber: 3);

      expect(row['assetId'], 'asset-9');
      expect(row['title'], 'IMG_0001.jpg');
      expect(row['fileName'], 'IMG_0001.jpg');
      expect(row['photosAlbumId'], 'album-iphone');
      expect(row['photosAlbumName'], 'Iphone');
      expect(row['photosCameraModel'], 'iPhone 15 Pro');
      expect(row['photosBatchId'], 'photos-3');
      expect(row['photosOperation'], 'shared_album_upload');
      expect(row['photosIsVideo'], 'false');
      expect(row['photosCreatedAt'], DateTime.utc(2020, 1, 1).toIso8601String());

      // `addJobs` requires exactly these two; everything else is optional,
      // so a missing optional key must never throw.
      expect(row.containsKey('assetId'), isTrue);
      expect(row.containsKey('title'), isTrue);
    });

    test('a video row says so, so include-videos can be re-checked later',
        () {
      final row = ScannedItem(
        asset: AssetEntity(id: 'asset-9', typeInt: 2, width: 100, height: 100),
        title: 'clip.mov',
        isVideo: true,
        destination: PhotosDestination.others,
        cameraModel: 'Pixel 8',
        albumId: 'album-others',
        albumName: 'Others',
        createdAt: DateTime.utc(2021, 6, 2),
      ).toQueueRow(batchNumber: 1);

      expect(row['photosIsVideo'], 'true');
      expect(row['photosAlbumId'], 'album-others');
      expect(row['photosBatchId'], 'photos-1');
    });

    test('a row can be fed straight to addJobs', () async {
      final scheduler = UploadScheduler();
      final row = ScannedItem(
        asset: AssetEntity(id: 'asset-9', typeInt: 1, width: 1, height: 1),
        title: 'IMG_0001.jpg',
        isVideo: false,
        destination: PhotosDestination.iphone,
        cameraModel: 'iPhone 15 Pro',
        albumId: 'album-iphone',
        albumName: 'Iphone',
        createdAt: DateTime.utc(2020, 1, 1),
      ).toQueueRow(batchNumber: 1);

      final accepted = await scheduler.addJobs(
        [row],
        '',
        '',
        destination: UploadDestination.sharedAlbum,
      );

      expect(accepted, ['asset-9']);
      final job = scheduler.sharedAlbumJobs.single;
      expect(job.photosAlbumId, 'album-iphone');
      expect(job.photosBatchId, 'photos-1');
      expect(job.photosIsVideo, isFalse);
    });
  });

  group('batch engine', () {
    /// A controller wired to a scripted scanner and a poster that always
    /// validates, so a whole run can be driven without PhotoKit or the
    /// native channel.
    Future<
      ({
        PhotosSyncController controller,
        _ScriptedScanner scanner,
        UploadScheduler scheduler,
        PhotosSyncStore store,
      })
    >
    buildRun(List<List<String>> windows) async {
      final settings = PhotosSyncSettings();
      await settings.load();
      await settings.setIphoneAlbum('id-iphone', 'Iphone');
      await settings.setOthersAlbum('id-others', 'Others');

      final store = PhotosSyncStore();
      await store.load();
      final scheduler = UploadScheduler();
      final scanner = _ScriptedScanner(
        settings: settings,
        store: store,
        reader: const _StubReader(),
      )..windows = windows;
      final controller = PhotosSyncController(
        settings: settings,
        store: store,
        scheduler: scheduler,
        poster: const _StubPoster(),
        scanner: scanner,
      );
      addTearDown(controller.dispose);
      return (
        controller: controller,
        scanner: scanner,
        scheduler: scheduler,
        store: store,
      );
    }

    test('a completion that lands after Stop still reaches the ledger',
        () async {
      final run = await buildRun([
        ['a1', 'a2'],
      ]);

      expect(await run.controller.start(), isTrue);
      await settle();
      expect(run.scanner.calls, 1);
      expect(
        run.scheduler.sharedAlbumBatchUnfinished('photos-1'),
        isTrue,
        reason: 'the batch is queued and still pending',
      );

      // Stop only stops *new* batches; the queue keeps pumping what it has.
      run.controller.stop();
      expect(run.controller.isIdle, isTrue);

      for (final job in run.scheduler.sharedAlbumBatch('photos-1')) {
        await run.scheduler.markCompleted(job.id);
      }
      await settle();

      // The confirmation still lands — a post that happened is a post that
      // happened, whatever the run state says.
      expect(run.store.isUploadedTo('a1', 'id-iphone'), isTrue);
      expect(run.store.isUploadedTo('a2', 'id-iphone'), isTrue);
      // And nothing was queued behind the Stop's back.
      expect(run.scanner.calls, 1);
      expect(run.controller.isIdle, isTrue);
    });

    test('a batch left in flight by a Stop is not orphaned by the next Start',
        () async {
      final run = await buildRun([
        ['a1'],
        ['a2'],
      ]);

      expect(await run.controller.start(), isTrue);
      await settle();
      run.controller.stop();

      // The queue finishes the old batch while nobody is running.
      for (final job in run.scheduler.sharedAlbumBatch('photos-1')) {
        await run.scheduler.markCompleted(job.id);
      }
      await settle();

      // Starting again must adopt that batch's result rather than numbering
      // a second batch over the top of it.
      expect(await run.controller.start(), isTrue);
      await settle();

      expect(run.store.isUploadedTo('a1', 'id-iphone'), isTrue);
      expect(run.scanner.calls, 2,
          reason: 'the first window was re-served to the new run');
      expect(run.scheduler.sharedAlbumBatch('photos-2'), hasLength(1));
      expect(run.scheduler.sharedAlbumBatch('photos-1'), hasLength(1));
    });

    test('rows the queue refuses as duplicates are counted as skipped',
        () async {
      final run = await buildRun([
        ['a1', 'a2'],
        ['a2', 'a3'], // a2 already has a photos job
      ]);

      expect(await run.controller.start(), isTrue);
      await settle();
      for (final job in run.scheduler.sharedAlbumBatch('photos-1')) {
        await run.scheduler.markCompleted(job.id);
      }
      await settle();

      // Batch two offered a2 again; the queue refused it. That refusal is a
      // real skip and has to show up in Overall Progress instead of
      // vanishing between "eligible" and "uploaded".
      expect(run.scanner.calls, 2);
      expect(run.scheduler.sharedAlbumBatch('photos-2'), hasLength(1));
      expect(run.store.skipped, 1);
      expect(run.controller.counts.skipped, 1);
    });

    test('a Skip press counts as skipped and marks nothing uploaded',
        () async {
      final run = await buildRun([
        ['a1'],
      ]);

      expect(await run.controller.start(), isTrue);
      await settle();

      final job = run.scheduler.sharedAlbumBatch('photos-1').single;
      await run.controller.skipOne(job.id);

      expect(run.store.skipped, 1);
      expect(run.scheduler.sharedAlbumBatch('photos-1'), isEmpty);
      // Skip means "not now", never "done".
      expect(run.store.isUploaded('a1'), isFalse);
    });

    test('finishing the walk sends the cursor home for the next run',
        () async {
      final run = await buildRun([
        ['a1'],
      ]);

      expect(await run.controller.start(), isTrue);
      await settle();
      expect(run.store.cursor, 1,
          reason: 'the first window advanced the checkpoint');

      for (final job in run.scheduler.sharedAlbumBatch('photos-1')) {
        await run.scheduler.markCompleted(job.id);
      }
      await settle();

      // The library is exhausted, so the run ends — and the next Start has
      // to re-walk from the top to pick up photos taken since, with the
      // ledger short-circuiting everything already decided.
      expect(run.controller.isIdle, isTrue);
      expect(run.store.cursor, 0);
      expect(run.store.isUploaded('a1'), isTrue);
    });
  });

  group('settle', () {
    test('the helper is used so the store save is not left dangling', () async {
      // Guards the settle() helper itself: if this ever stops waiting long
      // enough, the vault assertions above become flaky rather than failing
      // loudly here.
      var done = false;
      Future<void>.delayed(const Duration(milliseconds: 5))
          .then((_) => done = true);
      await settle();
      expect(done, isTrue);
    });
  });
}

/// Serves a scripted list of windows to the controller: one list of asset
/// ids per call to [nextBatch], then an empty, exhausted answer — which is
/// exactly what a real walk looks like from the controller's side, without
/// needing PhotoKit to say so.
class _ScriptedScanner extends PhotosLibraryScanner {
  _ScriptedScanner({
    required super.settings,
    required super.store,
    required super.reader,
  });

  List<List<String>> windows = [];
  int calls = 0;

  @override
  Future<bool> ensurePermission() async => true;

  @override
  Future<int> countEligible() async => 0;

  @override
  void invalidateLibrary() {}

  @override
  Future<PhotosScanResult> nextBatch({
    required int startPage,
    required int batchSize,
  }) async {
    final index = calls;
    calls++;
    if (index >= windows.length) {
      return PhotosScanResult(
        rows: const [],
        nextPage: startPage,
        exhausted: true,
        unclassifiedFound: 0,
      );
    }
    return PhotosScanResult(
      rows: [
        for (final id in windows[index].take(batchSize))
          ScannedItem(
            asset: AssetEntity(id: id, typeInt: 1, width: 1, height: 1),
            title: '$id.jpg',
            isVideo: false,
            destination: PhotosDestination.iphone,
            cameraModel: 'iPhone 15',
            albumId: 'id-iphone',
            albumName: 'Iphone',
            createdAt: DateTime.utc(2020, 1, 1),
          ),
      ],
      nextPage: startPage + 1,
      exhausted: false,
      unclassifiedFound: 0,
    );
  }
}

class _StubReader implements CameraMetadataReader {
  const _StubReader();

  @override
  Future<CameraMetadata> read(String assetId) async =>
      const CameraMetadata.failed('no_metadata');
}

class _StubPoster implements SharedAlbumPoster {
  const _StubPoster();

  @override
  Future<List<SharedAlbumInfo>> listAlbums() async => const [];

  @override
  Future<SharedAlbumInfo?> checkAlbum(String id) async => SharedAlbumInfo(
    id: id,
    title: id,
    assetCount: 0,
    canAdd: true,
  );

  @override
  Future<SharedAlbumPostResult> post({
    required String assetId,
    required String albumId,
  }) async =>
      const SharedAlbumPostResult(ok: true, code: 'posted', verified: true);

  @override
  Future<CameraMetadata> read(String assetId) async =>
      const CameraMetadata.failed('no_metadata');

  @override
  Future<List<Map<Object?, Object?>>> diagnose() async => const [];

  @override
  Future<SharedAlbumPostResult> dryRun(String albumId) async =>
      const SharedAlbumPostResult(ok: false, code: 'unsupported', error: '');

  @override
  Future<List<Map<Object?, Object?>>> probeMatrix(String albumId) async =>
      const [];
}
