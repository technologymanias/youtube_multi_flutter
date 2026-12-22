import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Everything the user configures for iCloud Shared Albums Sync.
///
/// Persisted with `SharedPreferences` under a `photos_sync_` prefix — the
/// same tier `master_sync.dart` uses for its flags, and the right one for
/// plain values that do not need keychain resilience. Album **ids** live here
/// too: they are not secrets, and a settings blob that could not be read
/// would silently re-route an upload.
///
/// A batch-size change is deliberately *not* applied mid-flight: the
/// controller reads [batchSize] when it asks for the next batch, so a running
/// batch finishes at the size it started with.
class PhotosSyncSettings extends ChangeNotifier {
  static const String _prefix = 'photos_sync_';

  /// The only values the batch-size control offers.
  static const List<int> batchSizes = [10, 20, 30, 50, 100];

  static const int defaultBatchSize = 20;

  /// Suggested names offered when the user has not picked an album yet.
  static const String suggestedIphoneAlbumName = 'Iphone';
  static const String suggestedOthersAlbumName = 'Others';

  String iphoneAlbumId = '';
  String iphoneAlbumName = '';
  String othersAlbumId = '';
  String othersAlbumName = '';

  int batchSize = defaultBatchSize;
  bool autoSync = true;
  bool autoContinue = true;
  bool sortOldestFirst = true;
  bool includePhotos = true;
  bool includeVideos = true;
  bool skipUploaded = true;
  bool retryFailed = true;

  bool loaded = false;

  bool get hasIphoneAlbum => iphoneAlbumId.isNotEmpty;
  bool get hasOthersAlbum => othersAlbumId.isNotEmpty;

  /// Both destinations must be configured before a sync may start — an
  /// unclassified item is never routed anywhere, and neither is a classified
  /// one without a home.
  bool get destinationsReady => hasIphoneAlbum && hasOthersAlbum;

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      iphoneAlbumId = prefs.getString('${_prefix}iphone_album_id') ?? '';
      iphoneAlbumName = prefs.getString('${_prefix}iphone_album_name') ?? '';
      othersAlbumId = prefs.getString('${_prefix}others_album_id') ?? '';
      othersAlbumName = prefs.getString('${_prefix}others_album_name') ?? '';
      batchSize = prefs.getInt('${_prefix}batch_size') ?? defaultBatchSize;
      if (!batchSizes.contains(batchSize)) batchSize = defaultBatchSize;
      autoSync = prefs.getBool('${_prefix}auto_sync') ?? true;
      autoContinue = prefs.getBool('${_prefix}auto_continue') ?? true;
      sortOldestFirst = prefs.getBool('${_prefix}oldest_first') ?? true;
      includePhotos = prefs.getBool('${_prefix}include_photos') ?? true;
      includeVideos = prefs.getBool('${_prefix}include_videos') ?? true;
      skipUploaded = prefs.getBool('${_prefix}skip_uploaded') ?? true;
      retryFailed = prefs.getBool('${_prefix}retry_failed') ?? true;
    } catch (e) {
      // A prefs failure must not stop the app booting: the defaults above are
      // exactly the documented defaults, so the feature still behaves.
      debugPrint('[PhotosSync] settings load failed: $e');
    }
    loaded = true;
    notifyListeners();
  }

  Future<void> _set(String key, Object value) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (value is String) {
        await prefs.setString('$prefix$key', value);
      } else if (value is bool) {
        await prefs.setBool('$prefix$key', value);
      } else if (value is int) {
        await prefs.setInt('$prefix$key', value);
      }
    } catch (e) {
      debugPrint('[PhotosSync] could not persist $key: $e');
    }
  }

  static String get prefix => _prefix;

  Future<void> setIphoneAlbum(String id, String name) async {
    iphoneAlbumId = id;
    iphoneAlbumName = name;
    await _set('iphone_album_id', id);
    await _set('iphone_album_name', name);
    notifyListeners();
  }

  Future<void> setOthersAlbum(String id, String name) async {
    othersAlbumId = id;
    othersAlbumName = name;
    await _set('others_album_id', id);
    await _set('others_album_name', name);
    notifyListeners();
  }

  Future<void> setBatchSize(int value) async {
    if (!batchSizes.contains(value)) return;
    batchSize = value;
    await _set('batch_size', value);
    notifyListeners();
  }

  Future<void> setAutoSync(bool value) async {
    autoSync = value;
    await _set('auto_sync', value);
    notifyListeners();
  }

  Future<void> setAutoContinue(bool value) async {
    autoContinue = value;
    await _set('auto_continue', value);
    notifyListeners();
  }

  Future<void> setSortOldestFirst(bool value) async {
    sortOldestFirst = value;
    await _set('oldest_first', value);
    notifyListeners();
  }

  Future<void> setIncludePhotos(bool value) async {
    includePhotos = value;
    await _set('include_photos', value);
    notifyListeners();
  }

  Future<void> setIncludeVideos(bool value) async {
    includeVideos = value;
    await _set('include_videos', value);
    notifyListeners();
  }

  Future<void> setSkipUploaded(bool value) async {
    skipUploaded = value;
    await _set('skip_uploaded', value);
    notifyListeners();
  }

  Future<void> setRetryFailed(bool value) async {
    retryFailed = value;
    await _set('retry_failed', value);
    notifyListeners();
  }

  /// Which configured album a destination routes to. Returns the album id, or
  /// `null` when nothing is configured — the caller turns that into a
  /// "configure this first" error rather than a job with no home.
  String? albumIdFor(bool isIphone) =>
      isIphone ? (hasIphoneAlbum ? iphoneAlbumId : null)
               : (hasOthersAlbum ? othersAlbumId : null);

  String albumNameFor(bool isIphone) =>
      isIphone
          ? (iphoneAlbumName.isNotEmpty
                ? iphoneAlbumName
                : suggestedIphoneAlbumName)
          : (othersAlbumName.isNotEmpty
                ? othersAlbumName
                : suggestedOthersAlbumName);
}
