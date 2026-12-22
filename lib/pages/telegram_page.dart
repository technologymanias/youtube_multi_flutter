import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:share_plus/share_plus.dart';

import '../services/telegram_service.dart';
import '../services/folder_store.dart';
import 'folder_strip.dart';
import 'phone_data_bar_buttons.dart';
import 'telegram_auth_page.dart';
import 'telegram_photo_viewer.dart';
import 'telegram_reel_player.dart';

class TelegramPage extends StatefulWidget {
  final TelegramService service;
  final Set<String> localTitles;
  final FolderStore? folderStore;

  /// Whether this copy is the page actually on screen.
  ///
  /// The shell mounts every PageView neighbor within scroll-cache range, so
  /// the session restore and history fetch wait for this to be true instead
  /// of firing just because the user swiped near the tab. Uploads never
  /// depend on it: `TelegramService` opens its own connection on demand.
  final bool active;

  const TelegramPage({
    Key? key,
    required this.service,
    this.localTitles = const {},
    this.folderStore,
    this.active = true,
  }) : super(key: key);

  @override
  State<TelegramPage> createState() => _TelegramPageState();
}

class _TelegramPageState extends State<TelegramPage> with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  List<SavedMessageItem> _messages = [];
  bool _loading = false;

  /// A scroll-triggered batch is in flight. Separate from [_loading],
  /// which only ever covers the first batch: the grid stays interactive
  /// while deeper pages arrive one at a time.
  bool _loadingMore = false;

  bool _needsAuth = false;
  bool _reauthRequired = false;
  String? _error;
  final Set<int> _selectedIds = {};
  int _tabIndex = 0;
  bool _deleting = false;
  bool _downloading = false;

  /// Folder the grid is filtered to, or `null` for everything.
  String? _selectedFolderId;

  /// Drives the batch gate: the grid asks for the next 50 whenever the
  /// user brings it within a screen of the bottom.
  final ScrollController _gridScrollCtrl = ScrollController();

  /// Whether the first session restore has been kicked off.
  ///
  /// Kept separate from [TelegramPage.active] so a copy that is built,
  /// passed over and only later shown still restores exactly once.
  bool _authChecked = false;

  @override
  void initState() {
    super.initState();
    widget.folderStore?.addListener(_onFoldersChanged);
    _gridScrollCtrl.addListener(_onGridScrolled);
    if (widget.active) _checkAuthOnce();
  }

  @override
  void didUpdateWidget(covariant TelegramPage old) {
    super.didUpdateWidget(old);
    if (widget.active && !old.active) _checkAuthOnce();
  }

  /// The deferred first load: the keychain read, the session restore and
  /// (if it succeeds) the whole history fetch only run once this tab is
  /// really on screen — construction alone used to start all of it, on
  /// every PageView neighbor the shell keeps in scroll-cache range.
  void _checkAuthOnce() {
    if (_authChecked) return;
    _authChecked = true;
    _checkAuth();
  }

  void _onFoldersChanged() {
    if (!mounted) return;
    // A deleted folder must not leave the grid filtered to something gone.
    if (_selectedFolderId != null &&
        widget.folderStore?.byId(_selectedFolderId) == null) {
      _selectedFolderId = null;
    }
    setState(() {});
  }

  @override
  void dispose() {
    widget.folderStore?.removeListener(_onFoldersChanged);
    _gridScrollCtrl.removeListener(_onGridScrolled);
    _gridScrollCtrl.dispose();
    super.dispose();
  }

  Future<void> _checkAuth() async {
    debugPrint('[TG] _checkAuth: restoring session…');
    final restored = await widget.service.tryRestoreSession();
    debugPrint('[TG] _checkAuth: restored=$restored');
    if (restored) {
      _loadMessages();
    } else {
      setState(() => _needsAuth = true);
    }
  }

  bool _isAuthError(Object e) {
    final s = e.toString().toLowerCase();
    // Only treat genuinely terminal auth failures as requiring a re-login.
    // "not connected" is usually a transient socket error — surfacing it as an
    // auth failure would offer a button that wipes a perfectly good session.
    return s.contains('session expired') ||
        s.contains('auth_key_unregistered') ||
        s.contains('session password needed');
  }

  Future<void> _loadMessages() async {
    setState(() {
      _loading = true;
      _loadingMore = false;
      _error = null;
      _reauthRequired = false;
      // A sync can drop messages the user deleted in Telegram; rebuild the
      // memo from what is actually coming in instead of the old list.
      _thumbFutures.clear();
      _thumbAttempts.clear();
    });
    try {
      // First batch only: one page per filter, enough to fill every tab
      // once and to read the totals. The rest of the history waits at the
      // bottom of the grid for the user to scroll to it.
      final msgs = await widget.service.startPagedSync(
        // Every source's first page lands in the grid as it arrives, so
        // each tab shows its newest items while the other filters answer.
        onPage: (soFar) {
          if (!mounted) return;
          setState(() => _messages = soFar);
        },
      );
      if (!mounted) return;
      setState(() {
        _messages = msgs;
        _loading = false;
      });
      // A tab whose own filter failed its first page comes up empty with
      // more to give; one automatic batch is the retry path that does not
      // need a scroll the empty grid cannot produce.
      if (_currentMessages.isEmpty) unawaited(_loadMore());
      WidgetsBinding.instance.addPostFrameCallback((_) => _prefetchThumbnails());
    } catch (e) {
      if (!mounted) return;
      if (_isAuthError(e)) {
        setState(() {
          _reauthRequired = true;
          _error = 'No input to reauthenticate';
          _loading = false;
        });
      } else {
        const prefix = 'Bad state: ';
        final msg = e.toString();
        setState(() {
          _error = msg.startsWith(prefix) ? msg.substring(prefix.length) : msg;
          _loading = false;
        });
      }
    }
  }

  /// Which service-side tab the current index reads from.
  TelegramTab get _telegramTab => switch (_tabIndex) {
        0 => TelegramTab.videos,
        1 => TelegramTab.photos,
        _ => TelegramTab.files,
      };

  bool get _canLoadMore =>
      !_loading &&
      !_loadingMore &&
      !_needsAuth &&
      !_reauthRequired &&
      widget.service.pagedHasMore(_telegramTab);

  /// The scroll gate: one more batch of [TelegramService.pagedBatchSize]
  /// items, requested only when the grid is near its bottom. The service
  /// round-robins this tab's filters, so a batch is a single request
  /// instead of the full-history walk the page used to kick off on open.
  Future<void> _loadMore() async {
    if (!_canLoadMore) return;
    setState(() => _loadingMore = true);
    try {
      final msgs = await widget.service.loadMorePaged(_telegramTab);
      if (!mounted) return;
      setState(() {
        _messages = msgs;
        _loadingMore = false;
        _error = null;
      });
      _prefetchThumbnails();
    } catch (e) {
      if (!mounted) return;
      if (_isAuthError(e)) {
        setState(() {
          _reauthRequired = true;
          _error = 'No input to reauthenticate';
          _loadingMore = false;
        });
      } else {
        // Keep the grid: the banner over it says what went wrong and shows
        // "what loaded so far", which is exactly the right fallback for a
        // failed batch.
        setState(() {
          _error = _friendly(e);
          _loadingMore = false;
        });
      }
    }
  }

  /// The scroll gate: within a screen of the bottom of a grid that can
  /// actually scroll, ask for the next batch. A grid with nothing to
  /// scroll — a folder holding three tiles — never fires this, so it
  /// cannot chain batches on its own.
  void _onGridScrolled() {
    if (!mounted || !_gridScrollCtrl.hasClients) return;
    final position = _gridScrollCtrl.position;
    if (position.maxScrollExtent > 0 && position.extentAfter < 600) {
      _loadMore();
    }
  }

  /// One future per tile. A `FutureBuilder` builds a fresh future on every
  /// rebuild, so without this every tap and tab switch restarted every
  /// thumbnail request in view.
  final Map<int, Future<Uint8List?>> _thumbFutures = {};

  /// How many times a tile has already been retried after an empty result.
  final Map<int, int> _thumbAttempts = {};

  Future<Uint8List?> _thumbFor(SavedMessageItem msg) {
    final key = msg.thumbnailId;
    if (key == null) return Future<Uint8List?>.value(null);
    final existing = _thumbFutures[key];
    if (existing != null) return existing;

    final future = widget.service.getThumbnail(msg);
    _thumbFutures[key] = future;
    future.then((bytes) {
      if (bytes != null) return;
      // Empty result: drop it so a later rebuild can ask again instead of
      // pinning the icon for the rest of the session. One nudge only — the
      // service de-dupes, so a tile that keeps failing settles on the icon.
      if (!identical(_thumbFutures[key], future)) return;
      _thumbFutures.remove(key);
      final tries = (_thumbAttempts[key] ?? 0) + 1;
      _thumbAttempts[key] = tries;
      if (tries > 1 || !mounted) return;
      Future.delayed(const Duration(seconds: 6), () {
        if (mounted) setState(() {});
      });
    });
    return future;
  }

  /// Warm the newest tiles while the grid scrolls, so swiping to another tab
  /// or further down the first screens finds the bytes already in the cache.
  ///
  /// Deliberately bounded: with the full history loaded this list can hold
  /// thousands of messages, and prefetching every thumbnail at once would
  /// fire thousands of downloads before the user has scrolled to any of them.
  /// Tiles outside the window still load on demand as they scroll in.
  static const int _prefetchLimit = 150;

  void _prefetchThumbnails() {
    if (!mounted) return;
    var started = 0;
    for (final msg in _messages) {
      if (started >= _prefetchLimit) break;
      if (msg.thumbnailId == null) continue;
      if (_thumbFutures.containsKey(msg.thumbnailId)) continue;
      _thumbFutures[msg.thumbnailId!] = widget.service.getThumbnail(msg);
      started++;
    }
  }

  Future<void> _reauthenticate() async {
    await widget.service.clearSession();
    if (!mounted) return;
    setState(() {
      _error = null;
      _reauthRequired = false;
      _loadingMore = false;
      _messages = [];
      _needsAuth = true;
    });
  }

  Future<void> _login() async {
    final result = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => TelegramAuthPage(service: widget.service)),
    );
    if (result == true) {
      setState(() => _needsAuth = false);
      _loadMessages();
    }
  }

  IconData _iconForType(SavedMediaType type) {
    switch (type) {
      case SavedMediaType.photo: return Icons.image;
      case SavedMediaType.video: return Icons.videocam;
      case SavedMediaType.audio: return Icons.audiotrack;
      case SavedMediaType.document: return Icons.insert_drive_file;
      case SavedMediaType.none: return Icons.description;
    }
  }

  Color _colorForType(SavedMediaType type) {
    switch (type) {
      case SavedMediaType.photo: return Colors.green;
      case SavedMediaType.video: return Colors.blue;
      case SavedMediaType.audio: return Colors.purple;
      case SavedMediaType.document: return Colors.orange;
      case SavedMediaType.none: return Colors.grey;
    }
  }

  List<SavedMessageItem> get _videoMessages =>
      _messages.where((m) => m.mediaType == SavedMediaType.video).toList();

  List<SavedMessageItem> get _imageMessages =>
      _messages.where((m) => m.mediaType == SavedMediaType.photo).toList();

  List<SavedMessageItem> get _fileMessages =>
      _messages.where((m) => m.mediaType == SavedMediaType.document || m.mediaType == SavedMediaType.audio).toList();

  /// Restricts a tab list to the selected folder. The pager and the grid must
  /// both go through this, otherwise a double-tap opens the wrong item.
  List<SavedMessageItem> _inFolder(List<SavedMessageItem> items) {
    final ids = widget.folderStore
        ?.filterIds(FolderScope.telegram, _selectedFolderId);
    if (ids == null) return items;
    return [for (final m in items) if (ids.contains('${m.id}')) m];
  }

  List<SavedMessageItem> get _visibleVideos => _inFolder(_videoMessages);
  List<SavedMessageItem> get _visibleImages => _inFolder(_imageMessages);
  List<SavedMessageItem> get _visibleFiles => _inFolder(_fileMessages);

  List<SavedMessageItem> get _currentMessages {
    switch (_tabIndex) {
      case 0: return _visibleVideos;
      case 1: return _visibleImages;
      default: return _visibleFiles;
    }
  }

  static const _tabLabels = ['Videos', 'Images', 'Files'];

  /// What the header count shows for [index]: the server's total for that
  /// tab's own filters, floored with what has actually loaded — so the
  /// number can never read lower than the grid behind it, and keeps
  /// climbing while photos sent as file are still being discovered.
  ///
  /// Null only when neither side has anything to say yet: no total came
  /// back and nothing in that tab has loaded.
  int? _tabTotalFor(int index) {
    final service = widget.service;
    final (total, loaded) = switch (index) {
      0 => (service.pagedTotal(TelegramTab.videos), _videoMessages.length),
      1 => (service.pagedTotal(TelegramTab.photos), _imageMessages.length),
      _ => (service.pagedTotal(TelegramTab.files), _fileMessages.length),
    };
    if (total == null) return loaded > 0 ? loaded : null;
    return total > loaded ? total : loaded;
  }

  int? get _tabTotal => _tabTotalFor(_tabIndex);

  static String _formatTotal(int? total) =>
      total == null ? '–' : NumberFormat.decimalPattern().format(total);

  void _openReel(int index) {
    final videos = _visibleVideos;
    if (index < 0 || index >= videos.length) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => TelegramReelPlayer(
          service: widget.service,
          videos: videos,
          initialIndex: index,
        ),
      ),
    );
  }

  void _openPhotos(int index) {
    final photos = _visibleImages;
    if (index < 0 || index >= photos.length) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => TelegramPhotoViewer(
          service: widget.service,
          photos: photos,
          initialIndex: index,
        ),
      ),
    );
  }

  void _openItem(SavedMessageItem msg) {
    if (msg.mediaType == SavedMediaType.video) {
      final index = _visibleVideos.indexOf(msg);
      if (index >= 0) _openReel(index);
    } else if (msg.mediaType == SavedMediaType.photo) {
      final index = _visibleImages.indexOf(msg);
      if (index >= 0) _openPhotos(index);
    }
  }

  /// What a long-press on [msg] carries: the whole selection when the tapped
  /// tile is part of it, otherwise just that one item.
  List<String> _dragPayload(SavedMessageItem msg) {
    if (_selectedIds.contains(msg.id)) {
      return [for (final id in _selectedIds) '$id'];
    }
    return ['${msg.id}'];
  }

  /// The long-press path for a multi-selection: one sheet to file every
  /// picked tile at once, rather than dragging them one chip at a time.
  Future<void> _moveSelectionToFolder() async {
    final store = widget.folderStore;
    if (store == null || _selectedIds.isEmpty) return;
    await showMoveToFolderSheet(
      context,
      store: store,
      scope: FolderScope.telegram,
      itemIds: [for (final id in _selectedIds) '$id'],
      currentFolderId: _selectedFolderId,
    );
  }

  /// Downloads everything selected and then hands the files to the system
  /// share sheet. Writing them to disk alone is invisible on iOS: the file
  /// lands in a folder the app never shows, so the button looks like it did
  /// nothing.
  Future<void> _downloadSelected() async {
    if (_selectedIds.isEmpty || _downloading) return;
    final toDownload =
        _messages.where((m) => _selectedIds.contains(m.id)).toList();
    if (toDownload.isEmpty) return;

    setState(() => _downloading = true);
    final downloaded = <String>[];
    final failures = <String>[];

    try {
      for (final item in toDownload) {
        final path = await widget.service.downloadVideoFile(
          item,
          onProgress: (_) {
            if (mounted) setState(() {});
          },
          onStatus: (msg) {
            if (!mounted) return;
            ScaffoldMessenger.of(context)
              ..hideCurrentSnackBar()
              ..showSnackBar(SnackBar(
                content: Text(msg),
                duration: const Duration(milliseconds: 900),
              ));
          },
          onError: (reason) => failures.add(reason),
        );
        if (path != null) {
          item.hasLocalCopy = true;
          downloaded.add(path);
        }
      }
    } catch (e) {
      // Nothing may escape silently: an exception here used to be an
      // unhandled future, which the user experiences as a dead button.
      failures.add(_friendly(e));
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
    if (!mounted) return;

    setState(() => _selectedIds.clear());

    final summary = downloaded.isEmpty
        ? (failures.isEmpty
            ? 'Nothing was downloaded'
            : 'Download failed: ${failures.first}')
        : failures.isEmpty
            ? 'Downloaded ${downloaded.length} item'
                '${downloaded.length == 1 ? '' : 's'}'
            : 'Downloaded ${downloaded.length}/${toDownload.length} — '
                '${failures.first}';
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(summary)));

    if (downloaded.isNotEmpty) await _shareDownloaded(downloaded);
  }

  /// Hands the finished files to the system share sheet, so they can go to
  /// Photos, Files, AirDrop, or anywhere else.
  Future<void> _shareDownloaded(List<String> paths) async {
    try {
      final files = [
        for (final p in paths)
          XFile(p, mimeType: _mimeTypeFor(p), name: p.split('/').last),
      ];
      await SharePlus.instance.share(ShareParams(
        files: files,
        subject: files.length == 1
            ? files.first.name
            : '${files.length} Telegram files',
      ));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open the share sheet: ${_friendly(e)}')),
      );
    }
  }

  static String? _mimeTypeFor(String path) {
    final ext = path.contains('.') ? path.split('.').last.toLowerCase() : '';
    switch (ext) {
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'png':
        return 'image/png';
      case 'gif':
        return 'image/gif';
      case 'webp':
        return 'image/webp';
      case 'mp4':
        return 'video/mp4';
      case 'mov':
        return 'video/quicktime';
      case 'm4a':
        return 'audio/mp4';
      case 'mp3':
        return 'audio/mpeg';
      case 'pdf':
        return 'application/pdf';
      case 'txt':
        return 'text/plain';
      default:
        return null;
    }
  }

  /// Removes the selection from Telegram itself, not just from the grid.
  ///
  /// The folder membership is dropped in the same pass: a message id that no
  /// longer resolves can never be filtered or opened again, so keeping it
  /// would only leave dead entries behind in the folder.
  Future<void> _deleteSelected() async {
    if (_selectedIds.isEmpty || _deleting) return;
    final ids = _selectedIds.toList()..sort();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.grey[900],
        title: const Text('Delete from Telegram?',
            style: TextStyle(color: Colors.white)),
        content: Text(
          'Delete ${ids.length} item${ids.length == 1 ? '' : 's'} from your '
          'Telegram Saved Messages. This cannot be undone.',
          style: TextStyle(color: Colors.grey[400]),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('Delete', style: TextStyle(color: Colors.red[300])),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _deleting = true);
    try {
      final removed = _messages.where((m) => ids.contains(m.id)).toList();
      await widget.service.deleteMessages(ids);
      await widget.folderStore?.clearMembership(
          FolderScope.telegram, [for (final id in ids) '$id']);
      if (!mounted) return;
      setState(() {
        _messages.removeWhere((m) => ids.contains(m.id));
        for (final m in removed) {
          if (m.thumbnailId != null) {
            _thumbFutures.remove(m.thumbnailId);
            _thumbAttempts.remove(m.thumbnailId);
          }
        }
        _selectedIds.clear();
        _deleting = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            'Deleted ${removed.length} item${removed.length == 1 ? '' : 's'} from Telegram'),
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _deleting = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Delete failed: ${_friendly(e)}')),
      );
    }
  }

  String _friendly(Object e) {
    const prefix = 'Bad state: ';
    final s = e.toString();
    return s.startsWith(prefix) ? s.substring(prefix.length) : s;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text('Telegram'),
        actions: [
          if (widget.folderStore != null && _selectedIds.isNotEmpty)
            IconButton(
              icon: const Icon(Icons.folder, color: Colors.amber),
              tooltip: 'Move to folder',
              onPressed: () => showMoveToFolderSheet(
                context,
                store: widget.folderStore!,
                scope: FolderScope.telegram,
                itemIds: [for (final id in _selectedIds) '$id'],
              ),
            ),
          if (widget.service.isAuthenticated && _selectedIds.isNotEmpty)
            IconButton(
              icon: _downloading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.green))
                  : const Icon(Icons.download, color: Colors.green),
              tooltip: 'Download',
              onPressed: _downloading ? null : _downloadSelected,
            ),
          if (widget.service.isAuthenticated && _selectedIds.isNotEmpty)
            IconButton(
              icon: _deleting
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.redAccent))
                  : const Icon(Icons.delete, color: Colors.redAccent),
              tooltip: 'Delete from Telegram',
              onPressed: _deleting ? null : _deleteSelected,
            ),
          // The media filters moved up here from their own row: one letter
          // each (V/P/F) keeps all three narrow enough to live in the bar,
          // and the grid gets the full height the old row used to eat. Only
          // shown once there is something to filter.
          if (_messages.isNotEmpty) ...[
            _buildAppBarTab(0, 'V', _tabTotalFor(0)),
            _buildAppBarTab(1, 'P', _tabTotalFor(1)),
            _buildAppBarTab(2, 'F', _tabTotalFor(2)),
          ],
          // Phone-data screens (C/L/N/T) beside the VPF filters — same
          // letter buttons as the Local page, blue to match this bar. Each
          // pushes its own list screen.
          ...phoneDataBarButtons(context, accent: Colors.blue),
          if (widget.service.isAuthenticated)
            IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: _loadMessages,
            ),
        ],
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_needsAuth) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.telegram, size: 80, color: Colors.blue[300]),
            const SizedBox(height: 16),
            const Text('Connect to Telegram', style: TextStyle(color: Colors.white, fontSize: 18)),
            const SizedBox(height: 8),
            Text('View your Saved Messages', style: TextStyle(color: Colors.grey[400], fontSize: 14)),
            const SizedBox(height: 24),
            ElevatedButton.icon(
              onPressed: _login,
              icon: const Icon(Icons.login),
              label: const Text('Sign In'),
              style: ElevatedButton.styleFrom(backgroundColor: Colors.blue),
            ),
          ],
        ),
      );
    }

    // History is filled in page by page, so the full-screen spinner only
    // applies before the first page lands; after that the grid stays up and
    // a slim bar shows the rest is still coming.
    if (_loading && _messages.isEmpty) {
      return const Center(child: CircularProgressIndicator(color: Colors.blue));
    }

    // A re-auth can only be answered from the full-screen prompt; a plain
    // fetch error over a half-filled grid just gets a banner so the messages
    // that did arrive stay usable.
    if (_error != null && (_messages.isEmpty || _reauthRequired)) {
      final bool reauth = _reauthRequired;
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              reauth ? Icons.lock_outline : Icons.error_outline,
              size: 48,
              color: (reauth ? Colors.orange : Colors.red)[300],
            ),
            const SizedBox(height: 12),
            Text(
              _error!,
              style: TextStyle(color: reauth ? Colors.orange[300] : Colors.red),
              textAlign: TextAlign.center,
            ),
            if (reauth) ...[
              const SizedBox(height: 8),
              Text(
                'Sign in to Telegram again to continue.',
                style: TextStyle(color: Colors.grey[400], fontSize: 13),
                textAlign: TextAlign.center,
              ),
            ],
            const SizedBox(height: 16),
            if (reauth)
              ElevatedButton.icon(
                onPressed: _reauthenticate,
                icon: const Icon(Icons.login),
                label: const Text('Reauthenticate'),
                style: ElevatedButton.styleFrom(backgroundColor: Colors.blue),
              )
            else
              ElevatedButton(onPressed: _loadMessages, child: const Text('Retry')),
          ],
        ),
      );
    }

    if (_messages.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.cloud_off, size: 64, color: Colors.grey[600]),
            const SizedBox(height: 16),
            Text('No saved messages with media', style: TextStyle(color: Colors.grey[400])),
          ],
        ),
      );
    }

    return Column(
      children: [
        if (_loading || _loadingMore)
          const LinearProgressIndicator(
              minHeight: 2, color: Colors.blue, backgroundColor: Colors.grey),
        if (_error != null && _messages.isNotEmpty)
          Container(
            width: double.infinity,
            color: Colors.red[900],
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(
              '${_friendly(_error!)} — showing what loaded so far',
              style: TextStyle(color: Colors.red[100], fontSize: 11),
              textAlign: TextAlign.center,
            ),
          ),
        if (widget.folderStore != null)
          Row(
            children: [
              Expanded(
                child: FolderStrip(
                  store: widget.folderStore!,
                  scope: FolderScope.telegram,
                  selectedId: _selectedFolderId,
                  onSelected: (id) => setState(() {
                    _selectedFolderId = id;
                    _selectedIds.clear();
                  }),
                ),
              ),
              // The one number the folder chips cannot carry: the total
              // behind the active tab, pinned to the right end of the row.
              Padding(
                padding: const EdgeInsets.only(left: 4, right: 12),
                child: Tooltip(
                  message: 'Total ${_tabLabels[_tabIndex]}',
                  child: Text(
                    _formatTotal(_tabTotal),
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ],
          ),
        Expanded(child: _buildGrid()),
      ],
    );
  }

  /// One media filter in the app bar: a single letter (V/P/F) with the full
  /// name and the tab's total as its tooltip. Switching tabs drops the
  /// selection — those ids belong to the list that was on screen.
  Widget _buildAppBarTab(int index, String letter, int? count) {
    final selected = _tabIndex == index;
    return Padding(
      padding: const EdgeInsets.only(right: 4),
      child: Tooltip(
        message: count == null
            ? _tabLabels[index]
            : '${_tabLabels[index]} ($count)',
        child: GestureDetector(
          onTap: () {
            setState(() {
              _tabIndex = index;
              _selectedIds.clear();
            });
            // A tab that is empty but not spent — its first page failed,
            // or it has more waiting — gets one batch straight away: an
            // empty grid has no bottom to scroll to.
            if (_currentMessages.isEmpty) unawaited(_loadMore());
          },
          behavior: HitTestBehavior.opaque,
          child: Container(
            width: 26,
            height: 26,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? Colors.blue : Colors.grey[900],
              borderRadius: BorderRadius.circular(6),
              border: Border.all(
                  color: selected ? Colors.blue : Colors.grey[700]!),
            ),
            child: Text(
              letter,
              style: TextStyle(
                  color: selected ? Colors.white : Colors.grey[400],
                  fontSize: 12,
                  fontWeight: FontWeight.bold),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildGrid() {
    final items = _currentMessages;
    final dateFmt = DateFormat('MMM d, HH:mm');
    if (items.isEmpty) {
      final inFolder = _selectedFolderId != null;
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(inFolder ? Icons.folder_open : Icons.cloud_off,
                size: 48, color: Colors.grey[600]),
            const SizedBox(height: 12),
            Text(
              inFolder
                  ? 'Nothing in this folder yet'
                  : 'No ${_tabIndex == 0 ? "videos" : _tabIndex == 1 ? "images" : "files"} found',
              style: TextStyle(color: Colors.grey[400]),
            ),
            if (inFolder)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text('Long-press a tile to drag it in here',
                    style: TextStyle(color: Colors.grey[600], fontSize: 12)),
              ),
          ],
        ),
      );
    }
    return RefreshIndicator(
      onRefresh: _loadMessages,
      child: GridView.builder(
        controller: _gridScrollCtrl,
        padding: const EdgeInsets.all(8),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 3,
          crossAxisSpacing: 6,
          mainAxisSpacing: 6,
          childAspectRatio: 0.7,
        ),
        itemCount: items.length,
        itemBuilder: (_, i) {
          final msg = items[i];
          final selected = _selectedIds.contains(msg.id);
          // A long-press either drags a tile onto a folder chip or asks where
          // the whole selection should go — never both, since the two would
          // fight over the same gesture. With several tiles picked, moving
          // the selection is what the gesture is for.
          final moveSelection = _selectedIds.length > 1 && selected;
          final tile = GestureDetector(
            onTap: () {
              setState(() {
                if (selected) {
                  _selectedIds.remove(msg.id);
                } else {
                  _selectedIds.add(msg.id);
                }
              });
            },
            onDoubleTap:
                (msg.mediaType == SavedMediaType.video ||
                        msg.mediaType == SavedMediaType.photo)
                    ? () => _openItem(msg)
                    : null,
            onLongPress: moveSelection ? _moveSelectionToFolder : null,
            child: Stack(
              children: [
                Container(
                  decoration: BoxDecoration(
                    color: Colors.grey[900],
                    borderRadius: BorderRadius.circular(8),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
                          child: msg.thumbnailId != null
                              ? FutureBuilder<Uint8List?>(
                                  future: _thumbFor(msg),
                                  builder: (_, snap) {
                                    if (snap.connectionState ==
                                        ConnectionState.waiting) {
                                      return Center(
                                        child: SizedBox(
                                          width: 22,
                                          height: 22,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            color: _colorForType(msg.mediaType),
                                          ),
                                        ),
                                      );
                                    }
                                    if (snap.hasData && snap.data != null) {
                                      return Image.memory(snap.data!,
                                          fit: BoxFit.cover);
                                    }
                                    return Center(
                                      child: Icon(_iconForType(msg.mediaType),
                                          size: 32,
                                          color: _colorForType(msg.mediaType)),
                                    );
                                  },
                                )
                              : Center(
                                  child: Icon(_iconForType(msg.mediaType), size: 32, color: _colorForType(msg.mediaType)),
                                ),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.all(4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (widget.folderStore != null &&
                                hasFolderTags(widget.folderStore!,
                                    FolderScope.telegram, '${msg.id}')) ...[
                              FolderTags(
                                store: widget.folderStore!,
                                scope: FolderScope.telegram,
                                itemId: '${msg.id}',
                              ),
                              const SizedBox(height: 3),
                            ],
                            Text(
                              msg.caption != null && msg.caption!.isNotEmpty
                                  ? msg.caption!
                                  : dateFmt.format(msg.date),
                              style: const TextStyle(
                                  color: Colors.white, fontSize: 10),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (msg.hasLocalCopy)
                  Positioned(
                    top: 4, left: 4,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.green,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const Text('LOCAL',
                          style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold)),
                    ),
                  ),
                if (msg.mediaType == SavedMediaType.video && !msg.hasLocalCopy)
                  Positioned(
                    top: 4, left: 4,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.blue,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const Text('VIDEO',
                          style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold)),
                    ),
                  ),
                if (msg.mediaType == SavedMediaType.photo && !msg.hasLocalCopy)
                  Positioned(
                    top: 4, left: 4,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.green,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const Text('IMAGE',
                          style: TextStyle(color: Colors.white, fontSize: 8, fontWeight: FontWeight.bold)),
                    ),
                  ),
                if (selected)
                  Positioned(
                    top: 4, right: 4,
                    child: Container(
                      padding: const EdgeInsets.all(2),
                      decoration: const BoxDecoration(
                        color: Colors.blue,
                        shape: BoxShape.circle,
                      ),
                        child: const Icon(Icons.check, color: Colors.white, size: 14),
                    ),
                  ),
              ],
            ),
          );
          if (moveSelection) return tile;
          return LongPressDraggable<List<String>>(
            data: _dragPayload(msg),
            feedback: Material(
              color: Colors.transparent,
              child: Container(
                width: 92,
                height: 116,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: _colorForType(msg.mediaType).withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: Colors.white24),
                ),
                child: Icon(_iconForType(msg.mediaType),
                    color: Colors.white, size: 36),
              ),
            ),
            childWhenDragging: Opacity(opacity: 0.3, child: tile),
            child: tile,
          );
        },
      ),
    );
  }
}
