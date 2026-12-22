import 'package:flutter/foundation.dart';
import 'package:photo_manager/photo_manager.dart';

import 'photos_sync_settings.dart';
import 'photos_sync_store.dart';
import 'shared_album_uploader.dart';

/// Walks the Photos library **incrementally** and turns a page range into
/// classified, ready-to-enqueue rows.
///
/// Three rules this class exists to keep:
///
///  * **Never load the library.** Work is one fixed-size page at a time
///    (`scanPageSize`), oldest first, and the caller keeps only the batch it
///    asked for. A 10 000-item library costs 10 000/50 fetches spread over
///    the whole run, not one array in memory.
///  * **Never upload.** The scanner discovers and prepares; every byte of
///    execution belongs to `UploadScheduler`.
///  * **Never guess.** An item with no camera model is *unclassified* — it
///    goes to the shelf for the user, and is not enqueued anywhere.
class PhotosLibraryScanner {
  PhotosLibraryScanner({
    required this.settings,
    required this.store,
    required this.reader,
  });

  final PhotosSyncSettings settings;
  final PhotosSyncStore store;
  final CameraMetadataReader reader;

  /// Page size of the underlying walk. **Fixed**: the persisted cursor is a
  /// page index, so changing this between runs would silently re-read or skip
  /// a chunk of the library.
  static const int scanPageSize = 50;

  /// How many pages one batch build may look at before giving up and coming
  /// back for more. Bounds the work when a library is mostly unclassified or
  /// already uploaded.
  static const int maxPagesPerBatch = 40;

  AssetPathEntity? _allPath;
  Future<bool>? _permission;

  /// Requests Photos access once per process and remembers the answer.
  Future<bool> ensurePermission() =>
      _permission ??= () async {
        try {
          final state = await PhotoManager.requestPermissionExtend();
          final ok =
              state == PermissionState.authorized ||
              state == PermissionState.limited;
          if (!ok) {
            debugPrint('[PhotosSync] Photos permission denied: $state');
          }
          return ok;
        } catch (e) {
          debugPrint('[PhotosSync] permission request failed: $e');
          return false;
        }
      }();

  /// The request type the current include-photos / include-videos switches
  /// ask for. Built fresh each batch so a settings change applies to the
  /// *next* batch, exactly like the batch size does.
  RequestType get _requestType {
    if (settings.includePhotos && settings.includeVideos) {
      return RequestType.common;
    }
    if (settings.includePhotos) return RequestType.image;
    if (settings.includeVideos) return RequestType.video;
    return RequestType.all; // neither: caller stops before scanning
  }

  /// Sort the way the user asked: oldest first by default, newest first when
  /// that switch is off. Always by creation date — never by filename or
  /// modification time, which would reorder a library under the cursor.
  FilterOptionGroup _filter() => FilterOptionGroup(
    orders: [
      OrderOption(
        type: OrderOptionType.createDate,
        asc: settings.sortOldestFirst,
      ),
    ],
    imageOption: const FilterOption(needTitle: true),
    videoOption: const FilterOption(needTitle: true),
  );

  /// The "All Photos" path for the configured media types, or null when the
  /// library is inaccessible.
  Future<AssetPathEntity?> _allPhotos() async {
    if (_allPath != null) return _allPath;
    try {
      final paths = await PhotoManager.getAssetPathList(
        type: _requestType,
        filterOption: _filter(),
      );
      for (final p in paths) {
        if (p.isAll) {
          _allPath = p;
          return p;
        }
      }
      if (paths.isNotEmpty) {
        _allPath = paths.first;
        return _allPath;
      }
    } catch (e) {
      debugPrint('[PhotosSync] could not list albums: $e');
    }
    return null;
  }

  /// Drops the cached path so a media-type change re-queries PhotoKit.
  void invalidateLibrary() => _allPath = null;

  /// How many items the configured filters leave in the library — the
  /// denominator of "Overall Progress". Counts only; no metadata is read.
  ///
  /// This is the **raw library total**, not "remaining": the card renders
  /// `uploaded / total` (240 of 5 000), and subtracting the ledger here
  /// would make it read `uploaded / (total - uploaded)` — a ratio that
  /// climbs toward 100 % twice as fast and can exceed it. Deduplication
  /// already happens in the walk, so the numerator and denominator stay
  /// measured against the same set.
  Future<int> countEligible() async {
    if (!settings.includePhotos && !settings.includeVideos) return 0;
    final path = await _allPhotos();
    if (path == null) return 0;
    try {
      return await path.assetCountAsync;
    } catch (e) {
      debugPrint('[PhotosSync] count failed: $e');
      return 0;
    }
  }

  /// Builds the next batch of enqueuable rows starting at [startPage].
  ///
  /// Returns the rows, the page index to persist as the new cursor, and
  /// whether the library ran out. Items already uploaded, items already
  /// classified (from an earlier run) and items the user decided about are
  /// skipped without costing a native metadata read; brand-new items with no
  /// camera model are recorded on the unclassified shelf and skipped.
  Future<PhotosScanResult> nextBatch({
    required int startPage,
    required int batchSize,
  }) async {
    final rows = <ScannedItem>[];
    final verdicts = <String, String>{};
    final shelf = <UnclassifiedItem>[];
    var page = startPage;
    var exhausted = false;
    var unclassifiedFound = 0;

    if (!settings.includePhotos && !settings.includeVideos) {
      return PhotosScanResult.empty;
    }
    final path = await _allPhotos();
    if (path == null) {
      return const PhotosScanResult(
        rows: [],
        nextPage: 0,
        exhausted: true,
        unclassifiedFound: 0,
        failed: 'Photos library is not accessible',
      );
    }

    var pagesRead = 0;
    while (rows.length < batchSize && pagesRead < maxPagesPerBatch) {
      final List<AssetEntity> pageAssets;
      try {
        pageAssets = await path.getAssetListPaged(
          page: page,
          size: scanPageSize,
        );
      } catch (e) {
        debugPrint('[PhotosSync] page $page fetch failed: $e');
        return PhotosScanResult(
          rows: rows,
          nextPage: page,
          exhausted: false,
          unclassifiedFound: unclassifiedFound,
          failed: 'Could not read the Photos library: $e',
        );
      }

      if (pageAssets.isEmpty) {
        exhausted = true;
        break;
      }

      for (final asset in pageAssets) {
        if (rows.length >= batchSize) break;
        final item = await _classify(asset, verdicts, shelf);
        if (item == null) continue;
        // An unclassified item is shelved for the user, never enqueued — and
        // it does not count toward the batch, so one gap in the metadata
        // cannot stall the run.
        if (item.isUnclassified) {
          unclassifiedFound++;
          continue;
        }
        rows.add(item);
      }

      pagesRead++;
      page++;
      // A short page is the last one PhotoKit has.
      if (pageAssets.length < scanPageSize) {
        exhausted = true;
        break;
      }
    }

    if (verdicts.isNotEmpty) store.applyClassifications(verdicts);
    if (shelf.isNotEmpty) store.noteUnclassifiedAll(shelf);

    return PhotosScanResult(
      rows: rows,
      nextPage: page,
      exhausted: exhausted,
      unclassifiedFound: unclassifiedFound,
    );
  }

  /// The classification rule, verbatim from the specification:
  ///
  /// ```dart
  /// if (cameraModel != null && cameraModel.isNotEmpty) {
  ///   destination = cameraModel.contains('iPhone', ignoreCase) ? iphone : others;
  /// } else {
  ///   destination = unclassified;
  /// }
  /// ```
  ///
  /// Returns null when the item is not eligible at all (filtered out, already
  /// uploaded, or already decided). An unclassified item is *returned* so the
  /// caller can shelve it, but it is never turned into a row.
  Future<ScannedItem?> _classify(
    AssetEntity asset,
    Map<String, String> verdicts,
    List<UnclassifiedItem> shelf,
  ) async {
    final isVideo = asset.type == AssetType.video;
    if (isVideo && !settings.includeVideos) return null;
    if (!isVideo && !settings.includePhotos) return null;
    if (asset.type == AssetType.audio) return null;

    if (settings.skipUploaded && store.isUploaded(asset.id)) return null;

    var destination = PhotosDestination.unclassified;
    var cameraModel = '';
    var reason = 'no_camera_model';

    final remembered = store.classificationOf(asset.id);
    if (remembered != null) {
      destination = PhotosDestinationLabel.fromPersisted(remembered);
      if (destination == PhotosDestination.unclassified) {
        reason = 'no_camera_model';
      }
    } else {
      CameraMetadata meta;
      try {
        meta = await reader.read(asset.id);
      } catch (e) {
        meta = const CameraMetadata.failed('metadata_read_failed');
        debugPrint('[PhotosSync] camera metadata failed for ${asset.id}: $e');
      }
      if (meta.hasModel) {
        cameraModel = meta.model;
        destination = classifyCameraModel(meta.model);
      } else {
        reason = meta.code;
      }
      if (destination == PhotosDestination.unclassified) {
        // Only a *genuinely absent* model is remembered as unclassified. A
        // transient failure (iCloud unreachable, permission blip) is left
        // undecided so a later pass can try again instead of freezing the
        // verdict forever.
        if (meta.isPermanentGap) {
          verdicts[asset.id] = PhotosDestination.unclassified.name;
        }
      } else {
        verdicts[asset.id] = destination.name;
      }
    }

    if (destination == PhotosDestination.unclassified) {
      final title = await _titleOf(asset);
      final createdAt = asset.createDateTime;
      shelf.add(
        UnclassifiedItem(
          id: asset.id,
          title: title,
          createdAt: createdAt,
          isVideo: isVideo,
          cameraMake: '',
          reason: reason,
        ),
      );
      return ScannedItem.unclassified(
        asset: asset,
        title: title,
        isVideo: isVideo,
        createdAt: createdAt,
      );
    }

    final albumId = settings.albumIdFor(destination == PhotosDestination.iphone);
    if (albumId == null) {
      // The controller validates before starting; hitting this means the
      // settings changed underneath a run. Skip rather than enqueue a job
      // with nowhere to go.
      debugPrint('[PhotosSync] no album configured for $destination');
      return null;
    }

    return ScannedItem(
      asset: asset,
      title: await _titleOf(asset),
      isVideo: isVideo,
      destination: destination,
      cameraModel: cameraModel,
      albumId: albumId,
      albumName: settings.albumNameFor(
        destination == PhotosDestination.iphone,
      ),
      createdAt: asset.createDateTime,
    );
  }

  Future<String> _titleOf(AssetEntity asset) async {
    try {
      final title = await asset.titleAsync;
      if (title.isNotEmpty) return title;
    } catch (e) {
      debugPrint('[PhotosSync] title read failed: $e');
    }
    return asset.id;
  }

  /// The pure rule, extracted so it can be unit-tested without PhotoKit.
  static PhotosDestination classifyCameraModel(String? cameraModel) {
    if (cameraModel == null || cameraModel.isEmpty) {
      return PhotosDestination.unclassified;
    }
    if (cameraModel.toLowerCase().contains('iphone')) {
      return PhotosDestination.iphone;
    }
    return PhotosDestination.others;
  }
}

/// One classified, ready-to-enqueue item.
class ScannedItem {
  const ScannedItem({
    required this.asset,
    required this.title,
    required this.isVideo,
    required this.destination,
    required this.cameraModel,
    required this.albumId,
    required this.albumName,
    required this.createdAt,
  }) : isUnclassified = false;

  const ScannedItem.unclassified({
    required this.asset,
    required this.title,
    required this.isVideo,
    required this.createdAt,
  }) : destination = PhotosDestination.unclassified,
       cameraModel = '',
       albumId = '',
       albumName = '',
       isUnclassified = true;

  final AssetEntity asset;
  final String title;
  final bool isVideo;
  final PhotosDestination destination;
  final String cameraModel;
  final String albumId;
  final String albumName;
  final DateTime createdAt;
  final bool isUnclassified;

  /// The row shape `UploadScheduler.addJobs` already accepts — string map,
  /// `assetId` + `title` plus the photos payload the job model reads back.
  ///
  /// The batch stamp is `'photos-$batchNumber'`, which is **exactly** the id
  /// `PhotosSyncController` submits under (`_activeBatchId`) and looks jobs up
  /// with (`UploadScheduler.sharedAlbumBatch`). The two sides must agree
  /// byte for byte: a mismatched id reads as "this batch has no jobs", which
  /// is indistinguishable from "this batch is finished" — the run would walk
  /// the whole library in one go with nothing ever tallying.
  Map<String, String> toQueueRow({required int batchNumber}) => {
    'assetId': asset.id,
    'title': title,
    'fileName': title,
    'photosAlbumId': albumId,
    'photosAlbumName': albumName,
    'photosCameraModel': cameraModel,
    'photosBatchId': 'photos-$batchNumber',
    'photosOperation': 'shared_album_upload',
    'photosIsVideo': isVideo ? 'true' : 'false',
    'photosCreatedAt': createdAt.toIso8601String(),
  };
}

class PhotosScanResult {
  const PhotosScanResult({
    required this.rows,
    required this.nextPage,
    required this.exhausted,
    required this.unclassifiedFound,
    this.failed,
  });

  static const PhotosScanResult empty = PhotosScanResult(
    rows: [],
    nextPage: 0,
    exhausted: true,
    unclassifiedFound: 0,
  );

  final List<ScannedItem> rows;
  final int nextPage;
  final bool exhausted;
  final int unclassifiedFound;
  final String? failed;

  bool get ok => failed == null;
}
