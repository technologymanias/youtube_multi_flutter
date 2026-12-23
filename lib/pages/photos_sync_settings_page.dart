import 'package:flutter/material.dart';

import '../services/photos_sync_settings.dart';
import '../services/photos_sync_store.dart';
import '../services/shared_album_uploader.dart';
import 'shared_album_poc_page.dart';

/// **Photos Sync Settings** — the drawer destination for the iCloud Shared
/// Albums Sync module.
///
/// Follows the app's existing conventions exactly: `grey[900]` cards at
/// radius 12, `grey[850]` option rows at radius 8, a 13px/w600 `grey[300]`
/// card title, 11px `grey[600]` help text, `Switch(activeThumbColor:
/// Colors.green)`, and the `showModalBottomSheet(backgroundColor:
/// Colors.grey[900])` selector with a green check on the chosen row that the
/// Home page already uses for its channel picker.
///
/// Albums are enumerated through PhotoKit's shared-album fetch — never
/// hardcoded, never guessed. The stored id is re-resolved on entry so a
/// deleted album shows as "reconfigure" instead of failing every upload.
class PhotosSyncSettingsPage extends StatefulWidget {
  const PhotosSyncSettingsPage({
    super.key,
    required this.settings,
    required this.store,
    this.poster = const PhotoKitSharedAlbumPoster(),
  });

  final PhotosSyncSettings settings;
  final PhotosSyncStore store;
  final SharedAlbumPoster poster;

  @override
  State<PhotosSyncSettingsPage> createState() => _PhotosSyncSettingsPageState();
}

class _PhotosSyncSettingsPageState extends State<PhotosSyncSettingsPage> {
  List<SharedAlbumInfo> _albums = const [];
  bool _loadingAlbums = false;
  String? _listError;
  String _iphoneStatus = 'Checking…';
  String _othersStatus = 'Checking…';
  bool _iphoneOk = false;
  bool _othersOk = false;

  @override
  void initState() {
    super.initState();
    widget.settings.addListener(_onChanged);
    _refreshAlbums();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.settings.removeListener(_onChanged);
    super.dispose();
  }

  Future<void> _refreshAlbums() async {
    setState(() {
      _loadingAlbums = true;
      _listError = null;
    });
    try {
      final albums = await widget.poster.listAlbums();
      setState(() => _albums = albums);
      await _validate();
    } catch (e) {
      setState(() => _listError = 'Could not read shared albums: $e');
    } finally {
      if (mounted) setState(() => _loadingAlbums = false);
    }
  }

  /// Re-resolves both stored ids and turns each into the validation line the
  /// card shows. Three outcomes only: configured-and-usable, configured-but
  /// not-postable, or gone.
  Future<void> _validate() async {
    final s = widget.settings;
    Future<(String, bool)> check(String id) async {
      if (id.isEmpty) return ('Not configured', false);
      try {
        final info = await widget.poster.checkAlbum(id);
        if (info == null) {
          return ('No longer accessible — choose again', false);
        }
        // `canAdd` is a hint, not a verdict. It has been observed answering
        // `false` for an album this app can post into, so it is shown as a
        // note and never used to fail validation — the post itself is the
        // real answer (and any refusal is caught in the native bridge).
        if (!info.canAdd) {
          return (
            'Validated · ${info.assetCount} items · '
                'iOS flag says “no” (hint only)',
            true,
          );
        }
        return ('Validated · ${info.assetCount} items', true);
      } catch (e) {
        return ('Could not verify: $e', false);
      }
    }

    final iphone = await check(s.iphoneAlbumId);
    final others = await check(s.othersAlbumId);
    if (!mounted) return;
    setState(() {
      _iphoneStatus = iphone.$1;
      _iphoneOk = iphone.$2;
      _othersStatus = others.$1;
      _othersOk = others.$2;
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: const Text('Photos Sync Settings')),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          _albumCard(
            isIphone: true,
            title: 'iPhone Shared Album',
            subtitle: 'Destination for media whose camera model says iPhone.',
            selected: s.iphoneAlbumName,
            configured: s.hasIphoneAlbum,
            status: _iphoneStatus,
            ok: _iphoneOk,
            suggested: PhotosSyncSettings.suggestedIphoneAlbumName,
          ),
          const SizedBox(height: 10),
          _albumCard(
            isIphone: false,
            title: 'Others Shared Album',
            subtitle:
                'Destination for media from any other phone or camera. '
                'Items with no camera model are never sent here.',
            selected: s.othersAlbumName,
            configured: s.hasOthersAlbum,
            status: _othersStatus,
            ok: _othersOk,
            suggested: PhotosSyncSettings.suggestedOthersAlbumName,
          ),
          const SizedBox(height: 10),
          _batchCard(s),
          const SizedBox(height: 10),
          _togglesCard(s),
          const SizedBox(height: 10),
          _advancedCard(s),
          const SizedBox(height: 10),
          _probeCard(),
          const SizedBox(height: 24),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- albums

  Widget _albumCard({
    required bool isIphone,
    required String title,
    required String subtitle,
    required String selected,
    required bool configured,
    required String status,
    required bool ok,
    required String suggested,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.grey[900],
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: ok
              ? Colors.green.withValues(alpha: 0.5)
              : configured
              ? Colors.amber.withValues(alpha: 0.5)
              : Colors.grey[800]!,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.photo_library,
                size: 18,
                color: ok ? Colors.green : Colors.grey[500],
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
            style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.4),
          ),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.grey[850],
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        configured && selected.isNotEmpty
                            ? selected
                            : 'Not selected  ·  suggested name “$suggested”',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: configured ? Colors.grey[200] : Colors.grey[500],
                          fontSize: 12,
                        ),
                      ),
                    ),
                    Text(
                      status,
                      style: TextStyle(
                        color: ok
                            ? Colors.green[300]
                            : configured
                            ? Colors.amber
                            : Colors.grey[600],
                        fontSize: 11,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _loadingAlbums ? null : () => _pickAlbum(isIphone),
                  style: OutlinedButton.styleFrom(
                    side: const BorderSide(color: Colors.blueGrey),
                    foregroundColor: Colors.grey[200],
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  icon: const Icon(Icons.swap_horiz, size: 16),
                  label: Text(configured ? 'Change album' : 'Choose album'),
                ),
              ),
              if (configured) ...[
                const SizedBox(width: 8),
                TextButton(
                  onPressed: () => _clear(isIphone),
                  child: const Text(
                    'Clear',
                    style: TextStyle(color: Colors.red, fontSize: 12),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _clear(bool isIphone) async {
    // An empty id is how "nothing is configured" is expressed; persisting the
    // empty string sends the card back to its initial state instead of
    // remembering a dead id.
    if (isIphone) {
      await widget.settings.setIphoneAlbum('', '');
    } else {
      await widget.settings.setOthersAlbum('', '');
    }
    await _validate();
  }

  Future<void> _pickAlbum(bool isIphone) async {
    if (_albums.isEmpty) await _refreshAlbums();
    if (!mounted) return;
    final chosen = await showModalBottomSheet<SharedAlbumInfo>(
      context: context,
      backgroundColor: Colors.grey[900],
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (ctx) => SafeArea(
        child: StatefulBuilder(
          builder: (ctx, setSheet) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        'iCloud Shared Albums',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (_loadingAlbums)
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.green,
                        ),
                      )
                    else
                      IconButton(
                        icon: const Icon(Icons.refresh, size: 18),
                        color: Colors.grey[400],
                        onPressed: () async {
                          await _refreshAlbums();
                          setSheet(() {});
                        },
                      ),
                  ],
                ),
              ),
              if (_listError != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 10),
                  child: Text(
                    _listError!,
                    style: TextStyle(color: Colors.red[300], fontSize: 12),
                  ),
                ),
              if (_albums.isEmpty && _listError == null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 20),
                  child: Text(
                    'No shared albums found. Create one in the Photos app '
                    '(Albums → + → New Shared Album), then tap refresh.',
                    style: TextStyle(color: Colors.grey[500], fontSize: 12),
                  ),
                ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 12),
                  children: [
                    for (final a in _albums)
                      ListTile(
                        dense: true,
                        // Selection is never blocked on the capability hint:
                        // a `false` here has been observed on albums that
                        // accept posts, so it is shown as a note only.
                        leading: Icon(
                          a.canAdd ? Icons.check_circle : Icons.help_outline,
                          size: 18,
                          color: a.canAdd ? Colors.green : Colors.amber[700],
                        ),
                        title: Text(
                          a.title.isEmpty ? 'Untitled album' : a.title,
                          style: TextStyle(color: Colors.grey[200], fontSize: 14),
                        ),
                        subtitle: Text(
                          '${a.assetCount} items'
                          '${a.canAdd ? '' : '  ·  iOS capability flag: no (hint only)'}',
                          style: TextStyle(
                            color: Colors.grey[600],
                            fontSize: 11,
                          ),
                        ),
                        trailing: const Icon(Icons.chevron_right, size: 18),
                        onTap: () => Navigator.pop(ctx, a),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (chosen != null) {
      if (isIphone) {
        await widget.settings.setIphoneAlbum(chosen.id, chosen.title);
      } else {
        await widget.settings.setOthersAlbum(chosen.id, chosen.title);
      }
      await _validate();
    }
  }

  // ------------------------------------------------------------ batch size

  Widget _batchCard(PhotosSyncSettings s) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: Colors.grey[900],
      borderRadius: BorderRadius.circular(12),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.numbers, size: 18, color: Colors.green),
            const SizedBox(width: 8),
            Text(
              'Photos Per Batch',
              style: TextStyle(
                color: Colors.grey[300],
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          'How many items are handed to the queue at a time. The next batch '
          'picks up the new size — a batch already running finishes at the '
          'size it started with.',
          style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.4),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final size in PhotosSyncSettings.batchSizes)
              _chip(
                label: '$size',
                selected: s.batchSize == size,
                onTap: () => s.setBatchSize(size),
              ),
          ],
        ),
      ],
    ),
  );

  Widget _chip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) => GestureDetector(
    onTap: onTap,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: selected ? Colors.green : Colors.grey[850],
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: selected ? Colors.black : Colors.grey[300],
          fontSize: 13,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w400,
        ),
      ),
    ),
  );

  // --------------------------------------------------------------- toggles

  Widget _togglesCard(PhotosSyncSettings s) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: Colors.grey[900],
      borderRadius: BorderRadius.circular(12),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Sync Preferences',
          style: TextStyle(
            color: Colors.grey[300],
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 10),
        _toggle(
          'Enable Automatic Sync',
          'Start a sync automatically and keep going while the app is open.',
          s.autoSync,
          s.setAutoSync,
        ),
        _toggle(
          'Automatically Continue Next Batch',
          'Fetch the next batch as soon as the current one reaches a '
              'terminal state.',
          s.autoContinue,
          s.setAutoContinue,
        ),
        _toggle(
          'Sort Oldest First',
          'Creation date ascending. Turn off to send newest first.',
          s.sortOldestFirst,
          s.setSortOldestFirst,
        ),
        _toggle(
          'Include Photos',
          null,
          s.includePhotos,
          // Guarded so both switches can never be off at once: a sync with
          // no media type at all would have nothing to scan.
          !s.includePhotos || s.includeVideos ? s.setIncludePhotos : null,
        ),
        _toggle(
          'Include Videos',
          null,
          s.includeVideos,
          !s.includeVideos || s.includePhotos ? s.setIncludeVideos : null,
        ),
        _toggle(
          'Skip Previously Uploaded Media',
          'Anything already confirmed in a shared album is never queued '
              'again.',
          s.skipUploaded,
          s.setSkipUploaded,
        ),
        _toggle(
          'Enable Failed Item Retry',
          'When a sync starts, failed photos jobs are put back in line once.',
          s.retryFailed,
          s.setRetryFailed,
        ),
      ],
    ),
  );

  /// One switch row. [onChanged] being null disables the control — used to
  /// stop the user switching *both* include toggles off, which would leave a
  /// sync with nothing at all to do.
  Widget _toggle(
    String label,
    String? help,
    bool value,
    Future<void> Function(bool)? onChanged,
  ) => Container(
    margin: const EdgeInsets.only(bottom: 6),
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(
      color: Colors.grey[850],
      borderRadius: BorderRadius.circular(8),
      border: Border.all(
        color: value ? Colors.green.withValues(alpha: 0.35) : Colors.transparent,
      ),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: TextStyle(color: Colors.grey[200], fontSize: 12),
              ),
            ),
            Text(
              value ? 'ON' : 'OFF',
              style: TextStyle(
                color: value ? Colors.green : Colors.grey[600],
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 8),
            Switch(
              value: value,
              onChanged: onChanged == null
                  ? null
                  : (v) {
                      onChanged(v);
                    },
              activeThumbColor: Colors.green,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
          ],
        ),
        if (help != null)
          Text(
            help,
            style: TextStyle(color: Colors.grey[600], fontSize: 10, height: 1.3),
          ),
      ],
    ),
  );

  // --------------------------------------------------------------- advanced

  Widget _advancedCard(PhotosSyncSettings s) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: Colors.grey[900],
      borderRadius: BorderRadius.circular(12),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Album Changes',
          style: TextStyle(
            color: Colors.grey[300],
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'Changing an album above does not re-upload anything that is '
          'already safely in the old one. Use an explicit resync when you '
          'really want the whole library sent to the new destination.',
          style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.4),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => _confirmResync(),
                style: OutlinedButton.styleFrom(
                  side: const BorderSide(color: Colors.amber),
                  foregroundColor: Colors.amber,
                  padding: const EdgeInsets.symmetric(vertical: 10),
                ),
                icon: const Icon(Icons.restart_alt, size: 16),
                label: const Text('Resync everything to the new album'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          'Keeps the upload history but forgets what was confirmed, so the '
          'next run treats every item as new. The unclassified shelf and the '
          'manual decisions are untouched.',
          style: TextStyle(color: Colors.grey[600], fontSize: 10, height: 1.3),
        ),
      ],
    ),
  );

  Future<void> _confirmResync() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: const Text(
          'Resync everything?',
          style: TextStyle(color: Colors.white, fontSize: 16),
        ),
        content: Text(
          'Every photo will be offered to the configured albums again. '
          'Items already in the right album are harmless — PhotoKit will '
          'simply hold a second copy — so only do this after pointing at a '
          'new destination.',
          style: TextStyle(color: Colors.grey[400], fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Resync', style: TextStyle(color: Colors.amber)),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await widget.store.clearLedger();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Upload history cleared. The next sync starts fresh.'),
      ),
    );
  }

  // ------------------------------------------------------------------ probe

  Widget _probeCard() => Container(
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
            const Icon(Icons.science, size: 18, color: Colors.blue),
            const SizedBox(width: 8),
            Text(
              'Shared Album API Probe',
              style: TextStyle(
                color: Colors.grey[300],
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          'Verifies on this device whether Apple actually lets this app '
          'enumerate, post into and confirm a shared album. Run it before a '
          'real sync if anything looks wrong.',
          style: TextStyle(color: Colors.grey[600], fontSize: 11, height: 1.4),
        ),
        const SizedBox(height: 10),
        OutlinedButton.icon(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const SharedAlbumPocPage()),
          ),
          style: OutlinedButton.styleFrom(
            side: const BorderSide(color: Colors.blue),
            foregroundColor: Colors.blue[200],
            padding: const EdgeInsets.symmetric(vertical: 10),
          ),
          icon: const Icon(Icons.bug_report, size: 16),
          label: const Text('Open probe'),
        ),
      ],
    ),
  );
}
