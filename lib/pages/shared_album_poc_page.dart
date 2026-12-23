import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';

import '../services/shared_album_uploader.dart';

/// **Phase 2 — Apple API feasibility probe.**
///
/// The spec is explicit: do not build the synchronisation engine on an
/// assumption about what Apple permits. This screen turns the three
/// unknowns into observed answers on the actual device:
///
///  1. Can a third-party app **enumerate** iCloud Shared Albums?
///     (`PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared)`)
///  2. Does iOS report the album as **editable**?
///     (`PHCollection.canPerformEditOperation(.addContent)`)
///  3. Will `PHAssetCollectionChangeRequest` actually **post** a real photo,
///     and can we **confirm** it by re-fetching the album?
///
/// Two extra steps sit between the capability *hint* and that real attempt:
/// **Diagnose** prints `canAdd/canRemove/canDelete/canRename` for every
/// album, and **Dry run** creates the change request for the selected album
/// while committing nothing. Together they tell a false-negative `canAdd`
/// from a genuine refusal before anything is written.
///
/// Nothing here is a simulation: step 5 posts one genuine asset and then
/// looks for it in the album. The verdict it prints is the same
/// `SharedAlbumPostResult` the production runner consumes, so what you read
/// here is exactly what a real batch would get.
class SharedAlbumPocPage extends StatefulWidget {
  const SharedAlbumPocPage({super.key});

  @override
  State<SharedAlbumPocPage> createState() => _SharedAlbumPocPageState();
}

class _SharedAlbumPocPageState extends State<SharedAlbumPocPage> {
  static const SharedAlbumPoster _poster = PhotoKitSharedAlbumPoster();

  final List<String> _log = [];
  List<SharedAlbumInfo> _albums = const [];
  SharedAlbumInfo? _selected;
  AssetEntity? _testAsset;
  bool _busy = false;
  PermissionState _permission = PermissionState.notDetermined;

  void _say(String line) {
    final stamp = DateTime.now().toIso8601String().substring(11, 19);
    setState(() => _log.insert(0, '[$stamp] $line'));
  }

  Future<void> _run(Future<void> Function() body) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await body();
    } catch (e) {
      _say('EXCEPTION: $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ------------------------------------------------------------ step 1+2

  Future<void> _checkPermission() => _run(() async {
    final state = await PhotoManager.requestPermissionExtend();
    setState(() => _permission = state);
    _say('Photos permission: $state');
    if (state != PermissionState.authorized && state != PermissionState.limited) {
      _say('STOP — the library is not readable, nothing else can be tested.');
    }
  });

  Future<void> _listAlbums() => _run(() async {
    _say('Fetching shared albums (PHAssetCollection .albumCloudShared)…');
    final albums = await _poster.listAlbums();
    setState(() {
      _albums = albums;
      if (_selected == null && albums.isNotEmpty) _selected = albums.first;
    });
    if (albums.isEmpty) {
      _say('No shared albums visible. Create one in Photos → Albums → + → '
          'New Shared Album, then refresh.');
      return;
    }
    for (final a in albums) {
      _say('“${a.title}”  id=${a.id}  items=${a.assetCount}  '
          'canAdd=${a.canAdd}');
    }
  });

  Future<void> _checkSelected() => _run(() async {
    final album = _selected;
    if (album == null) {
      _say('Pick an album first.');
      return;
    }
    final info = await _poster.checkAlbum(album.id);
    if (info == null) {
      _say('checkAlbum failed — the id does not resolve any more.');
      return;
    }
    _say('Re-resolved “${info.title}”: canAdd=${info.canAdd}, '
        '${info.assetCount} items.');
  });

  // ------------------------------------------------------- steps 3 + 4

  /// The capability table for every shared album — no side effects. Run
  /// before any attempt so a blanket `canAdd=false` can be told apart from
  /// "only this one album is refused".
  Future<void> _diagnose() => _run(() async {
    _say('Diagnosing every shared album (no changes are made)…');
    final rows = await _poster.diagnose();
    if (rows.isEmpty) {
      _say('No rows returned — native diagnose unavailable in this build?');
      return;
    }
    for (final r in rows) {
      _say(
        '“${r['title']}”  items=${r['assetCount']}  '
        'canAdd=${r['canAdd']}  canRemove=${r['canRemove']}  '
        'canDelete=${r['canDelete']}  canRename=${r['canRename']}  '
        'subtype=${r['subtype']}',
      );
    }
    _say('Rows with canAdd=false are a HINT only — dry run answers for real.');
  });

  /// Creates the change request for the selected album and commits nothing.
  /// If this says `editable` while `canAdd=false`, the hint is a false
  /// negative and the feature is not blocked.
  Future<void> _dryRun() => _run(() async {
    final album = _selected;
    if (album == null) {
      _say('Pick an album first.');
      return;
    }
    _say('Dry run on “${album.title}” (change request created, nothing '
        'committed)…');
    final result = await _poster.dryRun(album.id);
    if (result.ok) {
      _say('DRY RUN OK — code=${result.code}. PhotoKit accepted building a '
          'change request for this album; posting is likely to work.');
    } else {
      _say('DRY RUN FAILED — code=${result.code}'
          '${result.error.isEmpty ? '' : ' error=${result.error}'}');
      _say(_explain(result.code));
    }
  });

  // ------------------------------------------------------------- step 5

  Future<void> _pickTestAsset() => _run(() async {
    final paths = await PhotoManager.getAssetPathList(onlyAll: true);
    if (paths.isEmpty) {
      _say('No library path available.');
      return;
    }
    final all = paths.first;
    final count = await all.assetCountAsync;
    if (count == 0) {
      _say('The library is empty — nothing to post.');
      return;
    }
    // Newest first: the item the user is most willing to see appear in a
    // shared album twice is the one they just took.
    final page = await all.getAssetListPaged(page: 0, size: 1);
    if (page.isEmpty) {
      _say('Could not read an asset out of the library.');
      return;
    }
    setState(() => _testAsset = page.first);
    final title = await page.first.titleAsync;
    _say('Test asset selected: $title (${page.first.type.name})');
  });

  Future<void> _postTest() => _run(() async {
    final album = _selected;
    final asset = _testAsset;
    if (album == null) {
      _say('Pick a destination album first.');
      return;
    }
    if (asset == null) {
      _say('Pick a test photo first.');
      return;
    }
    _say('Posting ${asset.id} into “${album.title}” …');
    final result = await _poster.post(assetId: asset.id, albumId: album.id);
    if (result.ok) {
      _say('SUCCESS — verified: the album now contains this asset. '
          'code=${result.code}');
    } else {
      _say('FAILED — code=${result.code}'
          '${result.error.isEmpty ? '' : ' error=${result.error}'}');
      _say(_explain(result.code));
    }
  });

  Future<void> _readMetadata() => _run(() async {
    final asset = _testAsset;
    if (asset == null) {
      _say('Pick a test photo first.');
      return;
    }
    final meta = await _poster.read(asset.id);
    if (meta.hasModel) {
      _say('camera make="${meta.make}" model="${meta.model}" → '
          '${PhotosLibraryScannerShim.classify(meta.model)}');
    } else {
      _say('No camera model (code=${meta.code}) → Unclassified. '
          'This is the path older imports take.');
    }
  });

  String _explain(String code) => switch (code) {
    'not_authorized' =>
      'Photos access is missing. Grant it in Settings → Privacy → Photos.',
    'album_not_found' => 'The stored album id no longer resolves.',
    'not_a_shared_album' => 'That collection is not a shared album.',
    'add_not_allowed' =>
      'Apple reports this album as not editable by this app. This is now '
          'only a pre-check hint — the dry run and the real post decide. If '
          'the dry run also fails, a third-party app cannot post into it and '
          'the adapter must fall back to a user-confirmed workflow.',
    'change_request_unavailable' =>
      'PhotoKit returned no change request for a shared album — the same '
          'hard limit, expressed one layer deeper.',
    'change_failed' => 'performChanges reported an error (see above).',
    'change_exception' =>
      'PhotoKit raised an NSException while building or applying the '
          'change. Caught in the native bridge (never a crash). If this '
          'repeats for every album, iOS is refusing third-party writes to '
          'shared albums on this device/account.',
    'editable' =>
      'Dry run: PhotoKit created the change request successfully. The '
          'capability hint was a false negative — posting can proceed.',
    'accepted' =>
      'PhotoKit accepted the change request (verification follows).',
    'unsupported' => 'This build has no diagnose/dry-run support.',
    'change_rejected' => 'performChanges returned success=false.',
    'not_verified' =>
      'The change was accepted but the album does not show the asset yet. '
          'Not counted as a success — retry shortly.',
    'asset_not_found' => 'The asset id no longer resolves.',
    'native_unavailable' =>
      'The native component is not in this build — check that '
          'SharedAlbumSync.swift is in the Runner target.',
    _ => 'See the code above.',
  };

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: const Text('Shared Album API Probe')),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          _stepCard(
            step: '1',
            title: 'Photos permission',
            subtitle: 'Current state: ${_permission.name}',
            button: 'Check permission',
            onPressed: _checkPermission,
          ),
          const SizedBox(height: 10),
          _stepCard(
            step: '2',
            title: 'Enumerate shared albums',
            subtitle: _albums.isEmpty
                ? 'Not read yet'
                : '${_albums.length} album(s) found',
            button: 'List shared albums',
            onPressed: _listAlbums,
            trailing: _selected == null
                ? null
                : Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      'Selected: “${_selected!.title}” (canAdd='
                      '${_selected!.canAdd})',
                      style: TextStyle(color: Colors.grey[400], fontSize: 11),
                    ),
                  ),
          ),
          if (_albums.isNotEmpty) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final a in _albums)
                  ChoiceChip(
                    label: Text(a.title),
                    selected: _selected?.id == a.id,
                    onSelected: (_) => setState(() => _selected = a),
                    selectedColor: Colors.green,
                    labelStyle: TextStyle(
                      color: _selected?.id == a.id
                          ? Colors.black
                          : Colors.grey[300],
                      fontSize: 12,
                    ),
                    backgroundColor: Colors.grey[850],
                  ),
              ],
            ),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: _busy ? null : _checkSelected,
              style: OutlinedButton.styleFrom(
                side: const BorderSide(color: Colors.blueGrey),
                foregroundColor: Colors.grey[300],
              ),
              child: const Text('Re-resolve selected album id'),
            ),
          ],
          const SizedBox(height: 10),
          _stepCard(
            step: '3',
            title: 'Diagnose every album (read-only)',
            subtitle: 'Capability table: canAdd / canRemove / canDelete / '
                'canRename — no changes made',
            button: 'Run diagnosis',
            onPressed: _diagnose,
          ),
          const SizedBox(height: 10),
          _stepCard(
            step: '4',
            title: 'Dry run on the selected album',
            subtitle: 'Creates the change request, commits nothing. Answers '
                '“would this accept a post?” for real.',
            button: 'Dry run selected album',
            onPressed: _dryRun,
          ),
          const SizedBox(height: 10),
          _stepCard(
            step: '5',
            title: 'Camera metadata reader',
            subtitle: 'Classify by EXIF / QuickTime make+model',
            button: 'Read test asset metadata',
            onPressed: _readMetadata,
          ),
          const SizedBox(height: 10),
          _stepCard(
            step: '6',
            title: 'Post one real photo and confirm it',
            subtitle: _testAsset == null
                ? 'No test asset chosen'
                : 'Asset: ${_testAsset!.id}',
            button: 'Post test photo',
            onPressed: _postTest,
            danger: true,
            trailing: Padding(
              padding: const EdgeInsets.only(top: 8),
              child: OutlinedButton(
                onPressed: _busy ? null : _pickTestAsset,
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: Colors.blueGrey),
                  foregroundColor: Colors.grey[300],
                ),
                child: const Text('Choose newest photo as the test asset'),
              ),
            ),
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.grey[900],
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.grey[800]!),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.terminal, size: 16, color: Colors.green),
                    const SizedBox(width: 8),
                    Text(
                      'Probe log',
                      style: TextStyle(
                        color: Colors.grey[300],
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const Spacer(),
                    if (_log.isNotEmpty)
                      GestureDetector(
                        onTap: () => setState(() => _log.clear()),
                        child: Text(
                          'Clear',
                          style: TextStyle(
                            color: Colors.grey[500],
                            fontSize: 11,
                            decoration: TextDecoration.underline,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                if (_log.isEmpty)
                  Text(
                    'Nothing run yet. Go 1 → 6 in order.',
                    style: TextStyle(color: Colors.grey[600], fontSize: 11),
                  )
                else
                  for (final line in _log)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        line,
                        style: TextStyle(
                          color: line.contains('SUCCESS') ||
                                  line.contains('DRY RUN OK')
                              ? Colors.green[300]
                              : line.contains('FAILED') ||
                                      line.contains('EXCEPTION')
                                  ? Colors.red[300]
                                  : Colors.grey[400],
                          fontSize: 11,
                          height: 1.35,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
              ],
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  Widget _stepCard({
    required String step,
    required String title,
    required String subtitle,
    required String button,
    required VoidCallback onPressed,
    bool danger = false,
    Widget? trailing,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.grey[900],
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: danger
              ? Colors.amber.withValues(alpha: 0.4)
              : Colors.grey[800]!,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 22,
                height: 22,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: danger ? Colors.amber : Colors.green,
                  shape: BoxShape.circle,
                ),
                child: Text(
                  step,
                  style: TextStyle(
                    color: Colors.black,
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: TextStyle(
                    color: Colors.grey[300],
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            subtitle,
            style: TextStyle(color: Colors.grey[600], fontSize: 11),
          ),
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: _busy ? null : onPressed,
              style: OutlinedButton.styleFrom(
                side: BorderSide(color: danger ? Colors.amber : Colors.green),
                foregroundColor: danger ? Colors.amber : Colors.green[300],
                padding: const EdgeInsets.symmetric(vertical: 10),
              ),
              icon: _busy
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.green,
                      ),
                    )
                  : const Icon(Icons.play_arrow, size: 16),
              label: Text(button),
            ),
          ),
          if (trailing != null) trailing,
        ],
      ),
    );
  }
}

/// Local copy of the classification rule so the probe can show the verdict
/// without importing the scanner (which would drag `PhotoKit` bookkeeping
/// into a screen whose whole job is to be small and obvious).
class PhotosLibraryScannerShim {
  static String classify(String model) {
    if (model.isEmpty) return 'Unclassified';
    return model.toLowerCase().contains('iphone') ? 'iPhone' : 'Others';
  }
}
