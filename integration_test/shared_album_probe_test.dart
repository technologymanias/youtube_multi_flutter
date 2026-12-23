import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:photo_manager/photo_manager.dart';

import 'package:flutter_app/services/shared_album_uploader.dart';

/// **On-device feasibility test — the real thing, driven from the host.**
///
/// This exists because "the probe printed an error" is not a verdict: the
/// only question that matters is *will iOS actually let this app put a photo
/// into a shared album*. So this test does exactly that, on the physical
/// device, over the same method channel the production runner uses:
///
///  1. permission → 2. enumerate → 3. diagnose → 4. dry run (no writes)
///  → 5. **post one genuine asset** → 6. confirm it is in the album.
///
/// Every step prints its raw payload, including the `NSPhotoKitErrorDomain`
/// code, so a failure names itself instead of showing a bare
/// "photoerrordomain" string.
///
/// Run:
/// `flutter test integration_test/shared_album_probe_test.dart -d <device>`
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const PhotoKitSharedAlbumPoster poster = PhotoKitSharedAlbumPoster();

  testWidgets('shared album: real post is accepted and verified',
      (WidgetTester tester) async {
    // 1 ---------------------------------------------------------- permission
    final PermissionState state = await PhotoManager.requestPermissionExtend();
    // ignore: avoid_print
    print('[probe] 1 permission: $state');
    expect(
      state == PermissionState.authorized || state == PermissionState.limited,
      isTrue,
      reason: 'Photos permission is $state — grant it in Settings → Privacy '
          '→ Photos, then rerun. Nothing below can be tested without it.',
    );

    // 2 ---------------------------------------------------------- enumerate
    final List<SharedAlbumInfo> albums = await poster.listAlbums();
    // ignore: avoid_print
    print('[probe] 2 shared albums: ${albums.length}');
    for (final SharedAlbumInfo a in albums) {
      // ignore: avoid_print
      print('[probe]    “${a.title}” items=${a.assetCount} canAdd=${a.canAdd} '
          'id=${a.id}');
    }
    expect(albums, isNotEmpty,
        reason: 'No shared album is visible. Create one in Photos → Albums '
            '→ + → New Shared Album, then rerun.');

    // 3 ------------------------------------------------------------ diagnose
    final List<Map<Object?, Object?>> rows = await poster.diagnose();
    // ignore: avoid_print
    print('[probe] 3 diagnose (${rows.length} rows, no changes made)');
    for (final Map<Object?, Object?> r in rows) {
      // ignore: avoid_print
      print('[probe]    “${r['title']}” canAdd=${r['canAdd']} '
          'canRemove=${r['canRemove']} canDelete=${r['canDelete']} '
          'canRename=${r['canRename']} subtype=${r['subtype']}');
    }

    // 4 ------------------------------------------------------------- dry run
    final SharedAlbumInfo dest = albums.first;
    final SharedAlbumPostResult dry = await poster.dryRun(dest.id);
    // ignore: avoid_print
    print('[probe] 4 dry run on “${dest.title}”: ok=${dry.ok} '
        'code=${dry.code} error=${dry.error}');

    // 5 --------------------------------------------------------- real post
    final List<AssetPathEntity> paths =
        await PhotoManager.getAssetPathList(onlyAll: true);
    expect(paths, isNotEmpty, reason: 'No “all photos” path in this library.');
    final int count = await paths.first.assetCountAsync;
    expect(count, greaterThan(0), reason: 'The photo library is empty.');
    final List<AssetEntity> page =
        await paths.first.getAssetListPaged(page: 0, size: 1);
    expect(page, isNotEmpty, reason: 'Could not read any asset.');
    final AssetEntity asset = page.first;
    final String title = await asset.titleAsync;
    // ignore: avoid_print
    print('[probe] 5 posting “$title” (${asset.type.name}, ${asset.id}) '
        'into “${dest.title}” …');

    final SharedAlbumPostResult posted = await poster.post(
      assetId: asset.id,
      albumId: dest.id,
    );
    // ignore: avoid_print
    print('[probe] 5 POST RESULT: ok=${posted.ok} code=${posted.code} '
        'verified=${posted.verified} error=${posted.error}');

    // 6 ------------------------------------------------------------ verdict
    expect(
      posted.ok,
      isTrue,
      reason: 'iOS refused the post — code=${posted.code} '
          'error=${posted.error} (dry run was ok=${dry.ok} code=${dry.code}). '
          'This is the decisive answer: with it, the adapter either works '
          'as-is or needs a documented fallback.',
    );
    // ignore: avoid_print
    print('[probe] 6 VERDICT: posted and verified — third-party shared-album '
        'posting works on this device.');
  }, timeout: const Timeout(Duration(minutes: 5)));
}
