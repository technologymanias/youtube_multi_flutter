import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:fluttertoast/fluttertoast.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'services/upload_cancel.dart';

class YouTubeUploader {
  final String accessToken;
  final String selectedChannelId;

  YouTubeUploader(this.accessToken, {required this.selectedChannelId});

  static const String _uploadInitiationUrl =
      'https://www.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status';
  static const int _chunkSize = 1024 * 1024 * 5;
  static const int _maxRetries = 5;

  static Future<String> uploadVideo({
    required File file,
    required String accessToken,
    required String channelId,
    required String title,
    String description = '',
    required Function(double) onProgress,
  }) async {
    final totalSize = await file.length();

    final initRes = await http.post(
      Uri.parse(_uploadInitiationUrl),
      headers: {
        'Authorization': 'Bearer $accessToken',
        'Content-Type': 'application/json; charset=UTF-8',
        'X-Upload-Content-Type': 'video/*',
        'X-Upload-Content-Length': totalSize.toString(),
      },
      body: jsonEncode({
        'snippet': {
          'title': title,
          'description': description,
          'channelId': channelId
        },
        'status': {
          'privacyStatus': 'private',
        },
      }),
    );

    if (initRes.statusCode != 200) {
      Fluttertoast.showToast(
        msg: "Failed to initiate upload: ${initRes.body}",
        toastLength: Toast.LENGTH_LONG,
        gravity: ToastGravity.BOTTOM,
        backgroundColor: Colors.red,
        textColor: Colors.white,
      );
      throw Exception('Failed to initiate upload: ${initRes.body}');
    }

    final uploadUrl = initRes.headers['location'];
    if (uploadUrl == null) {
      Fluttertoast.showToast(
        msg: "Upload session URL not returned.",
        toastLength: Toast.LENGTH_LONG,
        gravity: ToastGravity.BOTTOM,
        backgroundColor: Colors.red,
        textColor: Colors.white,
      );
      throw Exception('Upload session URL not returned');
    }

    final stream = file.openRead();
    int offset = 0;

    await for (final List<int> chunk in stream.transform(StreamTransformer<List<int>, List<int>>.fromHandlers(
      handleData: (List<int> data, EventSink<List<int>> sink) {
        for (int i = 0; i < data.length; i += _chunkSize) {
          final end = (i + _chunkSize < data.length) ? i + _chunkSize : data.length;
          sink.add(data.sublist(i, end));
        }
      },
    ))) {
      int retries = 0;
      bool uploaded = false;

      while (!uploaded && retries < _maxRetries) {
        final chunkLength = chunk.length;
        final rangeHeader = 'bytes $offset-${offset + chunkLength - 1}/$totalSize';

        try {
          final uploadRes = await http.put(
            Uri.parse(uploadUrl),
            headers: {
              'Authorization': 'Bearer $accessToken',
              'Content-Length': chunkLength.toString(),
              'Content-Type': 'video/*',
              'Content-Range': rangeHeader,
            },
            body: chunk,
          );

          if (uploadRes.statusCode == 200 || uploadRes.statusCode == 201) {
            final resBody = jsonDecode(uploadRes.body);
            return resBody['id'];
          } else if (uploadRes.statusCode == 308) {
            offset += chunkLength;
            onProgress(offset / totalSize);
            uploaded = true;
          } else {
            throw HttpException(
              'Unexpected status code: ${uploadRes.statusCode}',
              uri: Uri.parse(uploadUrl),
            );
          }
        } catch (e) {
          retries++;
          if (retries >= _maxRetries) {
            Fluttertoast.showToast(
              msg: "Upload failed: $e",
              toastLength: Toast.LENGTH_LONG,
              gravity: ToastGravity.BOTTOM,
              backgroundColor: Colors.red,
              textColor: Colors.white,
            );
            rethrow;
          }
          await Future.delayed(Duration(seconds: 2 * retries));
        }
      }
    }

    Fluttertoast.showToast(
      msg: "Upload failed after maximum retries.",
      toastLength: Toast.LENGTH_LONG,
      gravity: ToastGravity.BOTTOM,
      backgroundColor: Colors.red,
      textColor: Colors.white,
    );
    throw Exception('Upload failed after maximum retries');
  }

  Future<String?> uploadResumable({
    required Uint8List videoBytes,
    required String title,
    String description = '',
    required Function(double) onProgress,
    bool Function()? shouldAbort,
  }) =>
      _resumable(
        totalSize: videoBytes.length,
        title: title,
        description: description,
        onProgress: onProgress,
        shouldAbort: shouldAbort,
        readChunk: (offset, length) async =>
            videoBytes.sublist(offset, offset + length),
      );

  /// The same resumable upload, read straight off disk.
  ///
  /// This is what makes several uploads at once affordable: a slot holds one
  /// 5 MB chunk rather than a whole video, so five in flight cost five
  /// chunks of RAM instead of five films' worth — which is exactly what
  /// used to force the concurrency setting down to a handful.
  ///
  /// [shouldAbort] is polled before each piece; when it answers yes the
  /// upload throws [UploadCancelled] rather than starting another piece, so
  /// a paused queue stops within one chunk instead of finishing the file.
  Future<String?> uploadResumableFile({
    required File file,
    required String title,
    String description = '',
    required Function(double) onProgress,
    bool Function()? shouldAbort,
  }) async {
    final totalSize = await file.length();
    final raf = file.openSync(mode: FileMode.read);
    try {
      return await _resumable(
        totalSize: totalSize,
        title: title,
        description: description,
        onProgress: onProgress,
        shouldAbort: shouldAbort,
        readChunk: (offset, length) async {
          raf.setPositionSync(offset);
          return raf.readSync(length);
        },
      );
    } finally {
      raf.closeSync();
    }
  }

  /// One resumable session: initiate, then push fixed-size pieces until the
  /// server answers with the video id. [readChunk] is the only difference
  /// between the in-memory and on-disk callers; [shouldAbort] is the pause
  /// switch, checked only *between* requests so a piece in flight always
  /// lands whole.
  ///
  /// Every response is classified instead of being retried blindly: 5xx/429/
  /// 408 and network faults back off (honouring `Retry-After`), a vanished
  /// session (404/410) re-initiates and restarts the file, and an ordinary
  /// 4xx — a bad token, a rejected title, a quota refusal — fails at once so
  /// the caller can refresh the credential rather than burn five attempts on
  /// an answer that will never change.
  Future<String?> _resumable({
    required int totalSize,
    required String title,
    required String description,
    required Function(double) onProgress,
    bool Function()? shouldAbort,
    required Future<List<int>> Function(int offset, int length) readChunk,
  }) async {
    void checkAbort() {
      if (shouldAbort?.call() == true) throw const UploadCancelled();
    }

    checkAbort(); // never even open a session for a queue that is paused
    var uploadUrl = await _initiateSession(
      totalSize: totalSize,
      title: title,
      description: description,
      shouldAbort: shouldAbort,
    );

    int offset = 0;
    int retries = 0;
    int sessionRestarts = 0;

    while (offset < totalSize) {
      checkAbort(); // between pieces: a paused queue never starts another
      final end = (offset + _chunkSize) > totalSize ? totalSize : (offset + _chunkSize);
      final chunk = await readChunk(offset, end - offset);
      final chunkLength = chunk.length;
      final rangeHeader = 'bytes $offset-${offset + chunkLength - 1}/$totalSize';

      http.Response uploadRes;
      try {
        uploadRes = await http.put(
          Uri.parse(uploadUrl),
          headers: {
            'Authorization': 'Bearer $accessToken',
            'Content-Length': chunkLength.toString(),
            'Content-Type': 'video/*',
            'Content-Range': rangeHeader,
          },
          body: chunk,
        ).timeout(const Duration(seconds: 180));
      } on UploadCancelled {
        rethrow;
      } catch (_) {
        // Socket dropped, DNS hiccup, stalled read — none of which say
        // anything about the session, so the same piece goes out again.
        retries++;
        if (retries >= _maxRetries) rethrow;
        await _backoff(retries, shouldAbort: shouldAbort);
        continue;
      }

      final code = uploadRes.statusCode;
      if (code == 200 || code == 201) return _videoIdOrNull(uploadRes);

      if (code == 308) {
        offset += chunkLength;
        // YouTube reports how many bytes it actually holds; when a response
        // was lost in flight we can be behind that number, and the next
        // Content-Range must start where the server says, not where we think.
        final stored = _storedBytes(uploadRes);
        if (stored != null && stored > offset && stored <= totalSize) {
          offset = stored;
        }
        onProgress(offset / totalSize);
        retries = 0;
        continue;
      }

      if (code == 404 || code == 410) {
        // The resumable session is gone (idle too long, or recycled while
        // the app was backgrounded). A new session only accepts byte 0, so
        // the file starts over — but only a couple of times, or a server
        // that keeps expiring sessions would loop forever.
        if (++sessionRestarts > 2) {
          throw Exception('Upload session expired repeatedly: ${_describe(uploadRes)}');
        }
        checkAbort();
        uploadUrl = await _initiateSession(
          totalSize: totalSize,
          title: title,
          description: description,
          shouldAbort: shouldAbort,
        );
        offset = 0;
        retries = 0;
        onProgress(0);
        continue;
      }

      if (_isRetryable(code)) {
        retries++;
        if (retries >= _maxRetries) {
          throw Exception('Upload failed after $retries attempts: ${_describe(uploadRes)}');
        }
        await _backoff(retries, response: uploadRes, shouldAbort: shouldAbort);
        continue;
      }

      // 400/401/403 and friends: the answer is about *this* request, not
      // about timing. Surface it immediately — the queue page recognises an
      // auth failure and retries once with a refreshed token.
      throw Exception('Upload failed: ${_describe(uploadRes)}');
    }

    return null;
  }

  /// Opens the resumable session, retrying only the failures that a wait can
  /// fix. A 4xx here (bad scope, rejected snippet, quota) is thrown straight
  /// through with a body short enough to read in a log line.
  Future<String> _initiateSession({
    required int totalSize,
    required String title,
    required String description,
    bool Function()? shouldAbort,
  }) async {
    for (var attempt = 0;; attempt++) {
      final http.Response initRes;
      try {
        initRes = await http.post(
          Uri.parse(_uploadInitiationUrl),
          headers: {
            'Authorization': 'Bearer $accessToken',
            'Content-Type': 'application/json; charset=UTF-8',
            'X-Upload-Content-Type': 'video/*',
            'X-Upload-Content-Length': totalSize.toString(),
          },
          body: jsonEncode({
            'snippet': {
              'title': title,
              'description': description,
              if (selectedChannelId.isNotEmpty) 'channelId': selectedChannelId,
            },
            'status': {'privacyStatus': 'private'},
          }),
        ).timeout(const Duration(seconds: 60));
      } catch (e) {
        if (attempt + 1 >= _maxRetries) rethrow;
        await _backoff(attempt + 1, shouldAbort: shouldAbort);
        continue;
      }

      if (initRes.statusCode == 200) {
        final uploadUrl = initRes.headers['location'];
        if (uploadUrl == null) throw Exception('Upload session URL not returned');
        return uploadUrl;
      }

      if (_isRetryable(initRes.statusCode) && attempt + 1 < _maxRetries) {
        await _backoff(attempt + 1, response: initRes, shouldAbort: shouldAbort);
        continue;
      }
      throw Exception('Failed to initiate upload: ${_describe(initRes)}');
    }
  }

  /// Whether the wait-then-try-again class: throttling, timeouts and server
  /// faults. Everything else (400/401/403/404 on initiation) is an answer
  /// about the request itself and never improves by repeating it.
  static bool _isRetryable(int status) =>
      status == 408 || status == 429 || status >= 500;

  /// Waits before the next attempt, preferring the server's `Retry-After`
  /// over our own backoff and capping the pause so one slow response cannot
  /// strand a slot for minutes. The wait is sliced so a queue that is paused
  /// or cancelled stops inside half a second instead of at the end of it.
  Future<void> _backoff(
    int attempt, {
    http.Response? response,
    bool Function()? shouldAbort,
  }) async {
    final hint = response == null ? null : _retryAfterSeconds(response);
    var seconds = hint ?? 2 * attempt;
    if (seconds < 1) seconds = 1;
    if (seconds > 60) seconds = 60;
    final until = DateTime.now().add(Duration(seconds: seconds));
    while (DateTime.now().isBefore(until)) {
      if (shouldAbort?.call() == true) return;
      await Future.delayed(const Duration(milliseconds: 500));
    }
  }

  /// `Retry-After` as delta-seconds; Google sends it that way on 429/503, and
  /// the HTTP-date form is accepted too in case a front proxy adds it.
  static int? _retryAfterSeconds(http.Response res) {
    final raw = res.headers['retry-after']?.trim();
    if (raw == null || raw.isEmpty) return null;
    final secs = int.tryParse(raw);
    if (secs != null) return secs < 0 ? null : secs;
    final when = DateTime.tryParse(raw);
    if (when == null) return null;
    final delta = when.difference(DateTime.now()).inSeconds;
    return delta < 0 ? null : delta;
  }

  /// How many bytes the server says it holds, from a 308's `Range` header
  /// (`bytes=0-5242879`), or null when the header is absent/unparsable.
  static int? _storedBytes(http.Response res) {
    final raw = res.headers['range']?.trim();
    if (raw == null) return null;
    final match = RegExp(r'^bytes=0-(\d+)$').firstMatch(raw);
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  /// The video id out of a completed (200/201) body.
  ///
  /// The real answer is a small JSON document, but anything on the path can
  /// substitute a page of HTML — and a finished upload must not be reported
  /// as a failure because `jsonDecode` choked on it, so the id is also
  /// hunted for textually before giving up. Null means "uploaded, but the
  /// id is not recoverable", which the queue records as a completion.
  static String? _videoIdOrNull(http.Response res) {
    try {
      final decoded = jsonDecode(res.body);
      if (decoded is Map) {
        final id = decoded['id'];
        if (id is String && id.isNotEmpty) return id;
      }
    } catch (_) {
      // fall through to the textual search
    }
    final match = RegExp(r'"id"\s*:\s*"([A-Za-z0-9_-]{6,})"').firstMatch(res.body);
    return match?.group(1);
  }

  /// A one-screen digest of a failed response: status first, then enough of
  /// the body to identify the error, never the whole thing (YouTube error
  /// pages carry request ids and stack-ish blobs nobody needs on screen).
  static String _describe(http.Response res) {
    final body = res.body.length > 300 ? '${res.body.substring(0, 300)}…' : res.body;
    return '${res.statusCode} $body';
  }

  /// Quota cost of one [updateVideoTitle] (YouTube charges 50 units for any
  /// write to `videos`), exposed so the back-fill screen can warn before it
  /// starts rather than after the daily budget is gone.
  static const int updateQuotaCost = 50;

  /// The full `snippet` currently on [videoId], or null when the video is not
  /// visible to this token or the request failed.
  ///
  /// Required before any update: `videos.update` with `part=snippet` replaces
  /// the whole snippet, so every omitted field — `categoryId` above all, which
  /// the API insists on — would otherwise be cleared.
  Future<Map<String, dynamic>?> getVideoSnippet(String videoId) async {
    final res = await http.get(
      Uri.parse(
          'https://www.googleapis.com/youtube/v3/videos?part=snippet&id=$videoId'),
      headers: {'Authorization': 'Bearer $accessToken'},
    );
    if (res.statusCode != 200) return null;
    final items = (jsonDecode(res.body)['items'] as List?) ?? const [];
    if (items.isEmpty) return null;
    final snippet = items.first['snippet'];
    return snippet is Map ? Map<String, dynamic>.from(snippet) : null;
  }

  /// Rewrites only the title of an existing video, leaving description, tags,
  /// categoryId, privacy and playlist placement untouched.
  ///
  /// Read-modify-write: the current snippet is fetched first and re-sent
  /// verbatim with a new title, because YouTube treats `part=snippet` as a
  /// full replacement.
  Future<bool> updateVideoTitle(
    String videoId,
    String newTitle, {
    int maxRetries = 3,
  }) async {
    if (videoId.isEmpty) return false;
    if (newTitle.isEmpty) {
      throw ArgumentError.value(newTitle, 'newTitle', 'must not be empty');
    }
    if (newTitle.length > 100) {
      // Better to fail loudly and let the caller re-fit the tag than to
      // silently upload a truncated title that no longer round-trips.
      throw ArgumentError.value(
          newTitle, 'newTitle', 'exceeds the 100-character YouTube limit');
    }

    for (var attempt = 1;; attempt++) {
      try {
        final snippet = await getVideoSnippet(videoId);
        if (snippet == null) return false;

        snippet['title'] = newTitle;

        final res = await http.put(
          Uri.parse('https://www.googleapis.com/youtube/v3/videos?part=snippet'),
          headers: {
            'Authorization': 'Bearer $accessToken',
            'Content-Type': 'application/json; charset=UTF-8',
          },
          body: jsonEncode({'id': videoId, 'snippet': snippet}),
        );
        if (res.statusCode == 200 || res.statusCode == 204) return true;
        if (res.statusCode == 403 || res.statusCode == 401) {
          // Scope/quota problems do not get better on retry.
          throw Exception('YouTube refused the title update '
              '(${res.statusCode}): ${res.body}');
        }
        throw Exception('Title update failed: ${res.statusCode} ${res.body}');
      } catch (e) {
        if (attempt >= maxRetries) rethrow;
        await Future.delayed(Duration(seconds: 2 * attempt));
      }
    }
  }

  Future<List<Map<String, String>>> listPlaylists() async {
    final res = await http.get(
      Uri.parse('https://www.googleapis.com/youtube/v3/playlists?part=snippet&mine=true&maxResults=50'),
      headers: {'Authorization': 'Bearer $accessToken'},
    );
    if (res.statusCode != 200) return [];
    final data = jsonDecode(res.body);
    return ((data['items'] as List?) ?? []).map<Map<String, String>>((p) => {
      'id': p['id'] as String? ?? '',
      'title': p['snippet']?['title'] as String? ?? '',
    }).toList();
  }

  Future<void> addToPlaylistById(String videoId, String playlistId) async {
    await http.post(
      Uri.parse('https://www.googleapis.com/youtube/v3/playlistItems?part=snippet'),
      headers: {
        'Authorization': 'Bearer $accessToken',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'snippet': {
          'playlistId': playlistId,
          'resourceId': {'kind': 'youtube#video', 'videoId': videoId},
        },
      }),
    );
  }

  Future<void> addVideoToPlaylist(String videoId, String playlistName) async {
    final findRes = await http.get(
      Uri.parse('https://www.googleapis.com/youtube/v3/playlists?part=snippet&mine=true'),
      headers: {'Authorization': 'Bearer $accessToken'},
    );
    if (findRes.statusCode != 200) return;

    final data = jsonDecode(findRes.body);
    final existing = (data['items'] as List?)?.firstWhere(
      (p) => (p['snippet']?['title'] as String?) == playlistName,
      orElse: () => null,
    );

    String? playlistId;
    if (existing != null) {
      playlistId = existing['id'] as String?;
    } else {
      final createRes = await http.post(
        Uri.parse('https://www.googleapis.com/youtube/v3/playlists?part=snippet'),
        headers: {
          'Authorization': 'Bearer $accessToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'snippet': {
            'title': playlistName,
            'description': 'Auto-created folder: $playlistName',
          },
        }),
      );
      if (createRes.statusCode == 200) {
        playlistId = jsonDecode(createRes.body)['id'] as String?;
      }
    }

    if (playlistId != null) {
      await http.post(
        Uri.parse('https://www.googleapis.com/youtube/v3/playlistItems?part=snippet'),
        headers: {
          'Authorization': 'Bearer $accessToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'snippet': {
            'playlistId': playlistId,
            'resourceId': {
              'kind': 'youtube#video',
              'videoId': videoId,
            },
          },
        }),
      );
    }
  }
}
