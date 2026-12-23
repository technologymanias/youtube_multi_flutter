/// The seam between the queue and Apple's Shared Album API.
///
/// Nothing above this interface knows *how* a photo reaches a shared album —
/// not the scanner, not the batch controller, not the queue page. That is
/// deliberate: `PHAssetCollectionChangeRequest` documents that it raises an
/// exception for a collection that refuses the change, and whether iOS really
/// lets a third-party app add to a shared album is verified on device by the
/// probe (`SharedAlbumPocPage`). If the answer is no, only the class below
/// this comment gets replaced.
///
/// Two rules the implementations must keep:
///
///  * **Never report a success that was not confirmed.** `ok` means the album
///    was re-fetched and the asset was found in it.
///  * **Always return a `code`** so the queue page can show why something
///    failed instead of a bare "failed".
library;

import 'package:flutter/services.dart';

/// Which of the two configured albums a piece of media belongs to.
///
/// `unclassified` is a real value, not a fallback: media with no camera model
/// is never routed anywhere automatically — it waits in the Unclassified
/// section for the user to decide.
enum PhotosDestination { iphone, others, unclassified }

extension PhotosDestinationLabel on PhotosDestination {
  String get label => switch (this) {
    PhotosDestination.iphone => 'iPhone',
    PhotosDestination.others => 'Others',
    PhotosDestination.unclassified => 'Unclassified',
  };

  String get persisted => name;

  static PhotosDestination fromPersisted(String? raw) =>
      PhotosDestination.values.firstWhere(
        (d) => d.name == raw,
        orElse: () => PhotosDestination.unclassified,
      );
}

/// One iCloud Shared Album as the settings screen needs to show it.
class SharedAlbumInfo {
  const SharedAlbumInfo({
    required this.id,
    required this.title,
    required this.assetCount,
    required this.canAdd,
  });

  final String id;
  final String title;
  final int assetCount;

  /// Apple's own answer to "may this app add to this collection?" — the
  /// validation status the settings screen displays.
  final bool canAdd;

  factory SharedAlbumInfo.fromMap(Map<Object?, Object?> map) => SharedAlbumInfo(
    id: map['id'] as String? ?? '',
    title: map['title'] as String? ?? '',
    assetCount: (map['assetCount'] as num?)?.toInt() ?? 0,
    canAdd: map['canAdd'] as bool? ?? false,
  );
}

/// The verdict of one post attempt. [code] is a stable machine string
/// (`posted`, `album_not_found`, `add_not_allowed`, …) and [error] is the
/// human line the UI shows.
class SharedAlbumPostResult {
  const SharedAlbumPostResult({
    required this.ok,
    required this.code,
    this.error = '',
    this.verified = false,
  });

  final bool ok;
  final String code;
  final String error;
  final bool verified;

  bool get albumMissing =>
      code == 'album_not_found' || code == 'not_a_shared_album';

  factory SharedAlbumPostResult.fromMap(Map<Object?, Object?> map) =>
      SharedAlbumPostResult(
        ok: map['ok'] as bool? ?? false,
        code: map['code'] as String? ?? 'unknown',
        error: map['error'] as String? ?? '',
        verified: map['verified'] as bool? ?? false,
      );

  factory SharedAlbumPostResult.failure(String code, String error) =>
      SharedAlbumPostResult(ok: false, code: code, error: error);
}

/// What the queue's runner calls. Implementations must be safe to call from
/// the upload path: no UI, no assumptions about being on the main thread
/// beyond what `MethodChannel` already guarantees.
///
/// It also carries [CameraMetadataReader] because both halves speak to the
/// same native component over the same channel: splitting them into two
/// objects would mean two adapters to keep in step for one platform call
/// surface.
abstract class SharedAlbumPoster implements CameraMetadataReader {
  /// Every shared album on the account, newest capability flags included.
  Future<List<SharedAlbumInfo>> listAlbums();

  /// Re-resolves a stored album id, so a deleted album or a revoked
  /// permission surfaces as one clear error instead of failing every job.
  Future<SharedAlbumInfo?> checkAlbum(String id);

  /// Posts [assetId] into [albumId] and confirms it landed.
  Future<SharedAlbumPostResult> post({
    required String assetId,
    required String albumId,
  });

  /// **Probe only.** The capability table (`canAdd`/`canRemove`/…) for every
  /// shared album, no side effects. Concrete default returns an empty list
  /// so test doubles need not implement it; the production adapter overrides
  /// it with the real native call.
  Future<List<Map<Object?, Object?>>> diagnose() async => const [];

  /// **Probe only.** Creates the change request for [albumId] and commits
  /// nothing — answers "would this album accept a post?" without touching
  /// it. Default reports `unsupported`; overridden by the production
  /// adapter.
  Future<SharedAlbumPostResult> dryRun(String albumId) async =>
      const SharedAlbumPostResult(ok: false, code: 'unsupported', error: '');

  /// **Probe only.** Isolated change attempts against [albumId] that vary
  /// one variable each (control album, non-PNG asset, request variant,
  /// same-block creation), used to locate the exact boundary behind a
  /// `PHPhotosErrorChangeNotSupported` (3300) refusal. Default returns an
  /// empty list; overridden by the production adapter.
  Future<List<Map<Object?, Object?>>> probeMatrix(String albumId) async =>
      const [];
}

/// Camera make/model for one asset. `photo_manager` exposes no EXIF at all,
/// so this reaches the native reader in `ios/Runner/SharedAlbumSync.swift`.
abstract class CameraMetadataReader {
  /// Never throws for a missing value: a failure comes back as its [CameraMetadata.code]
  /// so the shelf can tell "this photo really has no camera model" (permanent)
  /// from "the read failed this time" (worth retrying later).
  Future<CameraMetadata> read(String assetId);
}

class CameraMetadata {
  const CameraMetadata.ok({required this.make, required this.model})
    : code = 'ok';

  const CameraMetadata.failed(this.code) : make = '', model = '';

  /// `ok` when a model was read; otherwise a stable failure code
  /// (`no_metadata`, `asset_not_found`, `not_authorized`, …).
  final String code;
  final String make;
  final String model;

  bool get hasModel => code == 'ok' && model.trim().isNotEmpty;

  /// Whether a verdict drawn from this reading is permanent. Only these two
  /// mean "this item genuinely carries no camera model"; anything else is a
  /// transient condition the next pass may clear.
  bool get isPermanentGap =>
      code == 'no_metadata' || code == 'asset_not_found';

  factory CameraMetadata.fromMap(Map<Object?, Object?> map) =>
      map['ok'] == true
      ? CameraMetadata.ok(
          make: map['make'] as String? ?? '',
          model: map['model'] as String? ?? '',
        )
      : CameraMetadata.failed(map['code'] as String? ?? 'no_metadata');
}

/// The single production implementation. Talks to `SharedAlbumSync` over
/// `com.harlogs.youtubemulti/shared_album_sync`.
class PhotoKitSharedAlbumPoster
    implements SharedAlbumPoster, CameraMetadataReader {
  const PhotoKitSharedAlbumPoster();

  static const MethodChannel channel = MethodChannel(
    'com.harlogs.youtubemulti/shared_album_sync',
  );

  Future<Map<Object?, Object?>> _invoke(String method, [Object? args]) async {
    try {
      final raw = await channel.invokeMethod<Object?>(method, args);
      if (raw is Map) return raw;
      return <Object?, Object?>{'ok': false, 'code': 'no_response'};
    } on MissingPluginException {
      return <Object?, Object?>{
        'ok': false,
        'code': 'native_unavailable',
        'error': 'The native Shared Album component is not available',
      };
    } on PlatformException catch (e) {
      return <Object?, Object?>{
        'ok': false,
        'code': 'platform_error',
        'error': e.message ?? 'Platform error',
      };
    }
  }

  @override
  Future<List<SharedAlbumInfo>> listAlbums() async {
    final map = await _invoke('listSharedAlbums');
    if (map['ok'] != true) return const [];
    final raw = map['albums'];
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map)
          SharedAlbumInfo.fromMap(item),
    ];
  }

  @override
  Future<SharedAlbumInfo?> checkAlbum(String id) async {
    final map = await _invoke('checkAlbum', {'id': id});
    if (map['ok'] != true) return null;
    return SharedAlbumInfo.fromMap(map);
  }

  @override
  Future<SharedAlbumPostResult> post({
    required String assetId,
    required String albumId,
  }) async {
    final map = await _invoke('postAsset', {
      'assetId': assetId,
      'albumId': albumId,
    });
    return SharedAlbumPostResult.fromMap(map);
  }

  @override
  Future<CameraMetadata> read(String assetId) async {
    final map = await _invoke('cameraInfo', {'assetId': assetId});
    return CameraMetadata.fromMap(map);
  }

  @override
  Future<List<Map<Object?, Object?>>> diagnose() async {
    final map = await _invoke('diagnose');
    if (map['ok'] != true) return const [];
    final raw = map['albums'];
    if (raw is! List) return const [];
    return [for (final item in raw) if (item is Map) item];
  }

  @override
  Future<SharedAlbumPostResult> dryRun(String albumId) async {
    final map = await _invoke('dryRunAlbum', {'id': albumId});
    return SharedAlbumPostResult.fromMap(map);
  }

  @override
  Future<List<Map<Object?, Object?>>> probeMatrix(String albumId) async {
    final map = await _invoke('probeMatrix', {'id': albumId});
    if (map['ok'] != true) return const [];
    final raw = map['steps'];
    if (raw is! List) return const [];
    return [for (final item in raw) if (item is Map) item];
  }
}
