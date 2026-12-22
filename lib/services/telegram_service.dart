import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';
import 'package:t/t.dart' as t;
import 'package:tg/tg.dart' as tg;

import 'telegram_socket.dart';
import 'media_index.dart';
import 'upload_cancel.dart';
import 'upload_scheduler.dart';

class TelegramService extends ChangeNotifier {
  static const String _sessionKey = 'telegram_auth_session';

  /// Auth keys are per-datacenter. Without remembering which DC minted the
  /// key, every cold start reconnects to the default DC, the server cannot
  /// decrypt our requests, and the restore silently times out — which looks
  /// exactly like "I was logged out" and forces a fresh OTP login.
  static const String _dcKey = 'telegram_session_dc';
  static const String _defaultDestKey = 'telegram_default_destination';

  /// Which account is signed in, remembered across launches so the upload
  /// statistics can be scoped to it before the Telegram page has had a
  /// chance to reconnect.
  static const String _accountKeyKey = 'telegram_account_key';
  static const String _accountPhoneKey = 'telegram_account_phone';
  static const _storage = FlutterSecureStorage();

  /// Telegram's server decides whether a document is a "video" from the
  /// registered MIME type it receives, not from the filename. `video/$ext`
  /// sent `video/mov` for QuickTime files, which is not a real MIME type, so
  /// the server never set the video flag and the message landed in the
  /// chat's Files tab instead of Videos. Official clients always send
  /// `video/quicktime` for .mov.
  static const Map<String, String> _videoMimeTypes = {
    'mp4': 'video/mp4',
    'm4v': 'video/mp4',
    'mov': 'video/quicktime',
    'qt': 'video/quicktime',
    'avi': 'video/x-msvideo',
    'mkv': 'video/x-matroska',
    'webm': 'video/webm',
    '3gp': 'video/3gpp',
    '3g2': 'video/3gpp2',
    'mts': 'video/mp2t',
    'm2ts': 'video/mp2t',
    'ts': 'video/mp2t',
    'mpg': 'video/mpeg',
    'mpeg': 'video/mpeg',
    'wmv': 'video/x-ms-wmv',
    'flv': 'video/x-flv',
  };

  static const Map<String, String> _imageMimeTypes = {
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'png': 'image/png',
    'gif': 'image/gif',
    'bmp': 'image/bmp',
    'webp': 'image/webp',
    'heic': 'image/heic',
    'heif': 'image/heif',
    'tiff': 'image/tiff',
  };

  final int apiId;
  final String apiHash;

  tg.Client? _client;
  IoSocket? _ioSocket;
  bool _connected = false;
  bool _authenticated = false;
  StreamSubscription? _streamSub;

  String? _phoneNumber;
  t.AuthSentCode? _sentCode;
  t.DcOption _currentDc = const t.DcOption(
    id: 1,
    ipv6: false,
    mediaOnly: false,
    tcpoOnly: false,
    cdn: false,
    static: false,
    thisPortOnly: false,
    ipAddress: '149.154.167.50',
    port: 443,
  );
  final List<t.DcOption> _dcs = [];

  TelegramService({required this.apiId, required this.apiHash});

  bool get isConnected => _connected;
  bool get isAuthenticated => _authenticated;

  /// The signed-in Telegram account as a stable id (Telegram's user id never
  /// changes for one phone number), used to scope "Telegram today" to the
  /// account whose uploads it is counting. Null until it is known.
  String? get accountKey => _accountKey;

  /// The same account as a displayable phone number, for labelling the
  /// number on the stats page. Null when Telegram did not hand one over.
  String? get accountPhone => _accountPhone;

  String? _accountKey;
  String? _accountPhone;

  /// Reads the remembered account so counts are scoped from the first
  /// frame, without waiting for a connection that may only happen when the
  /// Telegram page is opened.
  Future<void> loadAccountKey() async {
    try {
      final key = await _storage.read(key: _accountKeyKey);
      final phone = await _storage.read(key: _accountPhoneKey);
      if (key == null || key.isEmpty) return;
      final changed = key != _accountKey || phone != _accountPhone;
      _accountKey = key;
      _accountPhone = (phone == null || phone.isEmpty) ? null : phone;
      if (changed) notifyListeners();
    } catch (e) {
      debugPrint('[TG] could not read stored account: $e');
    }
  }

  /// Resolves who is signed in, unless that is already known. [force]
  /// discards the remembered answer first — needed after signing into a
  /// possibly different account, where the cached id belongs to the one
  /// logged out.
  /// The account probe currently on the wire, shared by every caller.
  ///
  /// Several uploads start within milliseconds of each other, and each one
  /// asks who it is going to — letting them all put a `getUsers` on the
  /// shared socket at once is exactly the concurrent-request situation
  /// [_UploadLink] exists to avoid, so they share a single round trip.
  Future<String?>? _accountKeyInFlight;

  Future<String?> ensureAccountKey({bool force = false}) {
    if (force) {
      // Both, not just the id: a label from the previous account must not
      // outlive the number it belonged to.
      _accountKey = null;
      _accountPhone = null;
      _accountKeyInFlight = null;
    }
    if (_accountKey != null && _accountKey!.isNotEmpty) {
      return Future<String?>.value(_accountKey);
    }
    final running = _accountKeyInFlight;
    if (running != null) return running;
    final probe = _resolveAccountKey();
    _accountKeyInFlight = probe;
    return probe.whenComplete(() {
      if (identical(_accountKeyInFlight, probe)) _accountKeyInFlight = null;
    });
  }

  Future<String?> _resolveAccountKey() async {
    try {
      if (_client == null) return _accountKey;
      final res = await _client!.users
          .getUsers(id: [const t.InputUserSelf()])
          .timeout(const Duration(seconds: 15));
      if (res.error != null || res.result == null) return _accountKey;
      final users = res.result as t.Vector<t.UserBase>;
      for (final u in users.items) {
        if (u is t.User) {
          await _rememberAccount(u);
          break;
        }
      }
    } catch (e) {
      debugPrint('[TG] could not resolve signed-in account: $e');
    }
    return _accountKey;
  }

  /// Records [user] as the signed-in account, persisting it so the counts
  /// stay scoped to the same phone number after a restart.
  Future<void> _rememberAccount(t.User user) async {
    final key = '${user.id}';
    final phone =
        (user.phone == null || user.phone!.isEmpty) ? null : '+${user.phone}';
    final changed = key != _accountKey || phone != _accountPhone;
    _accountKey = key;
    _accountPhone = phone;
    if (!changed) return;
    try {
      await _storage.write(key: _accountKeyKey, value: key);
      if (phone != null) {
        await _storage.write(key: _accountPhoneKey, value: phone);
      } else {
        await _storage.delete(key: _accountPhoneKey);
      }
    } catch (e) {
      debugPrint('[TG] could not persist signed-in account: $e');
    }
    notifyListeners();
  }

  /// Production datacenters, used only when a session was saved without a DC.
  static t.DcOption _mkDc(int id, String ip) => t.DcOption(
        id: id,
        ipv6: false,
        mediaOnly: false,
        tcpoOnly: false,
        cdn: false,
        static: false,
        thisPortOnly: false,
        ipAddress: ip,
        port: 443,
      );

  static final Map<int, t.DcOption> _knownDcs = {
    for (final e in [
      [1, '149.154.167.50'],
      [2, '149.154.167.51'],
      [3, '149.154.167.54'],
      [4, '149.154.167.91'],
      [5, '149.154.167.99'],
    ])
      e[0] as int: _mkDc(e[0] as int, e[1] as String),
  };

  Future<bool> tryRestoreSession() async {
    final saved = await _storage.read(key: _sessionKey);
    if (saved == null) {
      debugPrint('tryRestoreSession: no stored session in keychain');
      return false;
    }

    final storedDc = await _readStoredDc();
    final candidates = <t.DcOption?>[];
    if (storedDc != null) {
      candidates
        ..add(storedDc) // remembered DC — the fast, normal path
        ..add(null); // then the default, as a safety net
    } else {
      // Older builds stored only the key. An auth key is only valid on the DC
      // that minted it; the others drop our packets without replying, which
      // looks exactly like a hang. Probe them so the user keeps the session
      // instead of being asked to sign in with a new OTP.
      candidates.add(null);
      candidates.addAll(_knownDcs.values.where((d) => d.id != 1));
    }

    Object? lastError;
    for (var i = 0; i < candidates.length; i++) {
      final dc = candidates[i];
      try {
        await _connectWithKey(
          saved,
          dc: dc,
          initTimeoutSec: i == 0 ? 20 : 10,
        );

        // Cheap authorized round-trip: proves the stored key is still one
        // Telegram recognises before we declare the session restored.
        final check = await _client!.users
            .getUsers(id: [const t.InputUserSelf()])
            .timeout(const Duration(seconds: 15));
        final err = check.error;
        if (err != null && err.errorMessage == 'AUTH_KEY_UNREGISTERED') {
          debugPrint('Stored auth key no longer registered — clearing session');
          await clearSession();
          return false;
        }
        if (check.result == null) {
          throw StateError('Telegram session check failed: $err');
        }

        _authenticated = true;
        // The check already asked Telegram who holds this key, so reading
        // the answer costs nothing and pins the stats to this account.
        final users = check.result as t.Vector<t.UserBase>;
        for (final u in users.items) {
          if (u is t.User) {
            await _rememberAccount(u);
            break;
          }
        }
        await _persistDc();
        notifyListeners();
        // The session is back, so the pool can now open the connections the
        // queue's concurrency setting asks for — doing it earlier would only
        // fail, because there is no auth key to build them from yet.
        unawaited(_fillUploadPool());
        return true;
      } catch (e) {
        lastError = e;
        debugPrint(
            'tryRestoreSession dc=${dc?.id ?? "default"} failed: $e');
        await disconnect();
        if (_isNonRetryable(e)) return false;
      }
    }

    // Transient failure (socket timeout, flaky wifi): keep the stored session
    // so the next attempt can still restore it. Never overwrite or delete it.
    debugPrint('tryRestoreSession giving up, stored session kept: $lastError');
    return false;
  }

  Future<void> _connectWithKey(
    String sessionJson, {
    t.DcOption? dc,
    int initTimeoutSec = 30,
  }) async {
    final json = jsonDecode(sessionJson);
    final authKey = tg.AuthorizationKey.fromJson(json);
    await _doConnect(authKey: authKey, dc: dc, initTimeoutSec: initTimeoutSec);
  }

  Future<void> _doConnect({
    tg.AuthorizationKey? authKey,
    t.DcOption? dc,
    int initTimeoutSec = 30,
  }) async {
    dc ??= _currentDc;
    debugPrint('[Connect] dc=${dc.id} ${dc.ipAddress}:${dc.port} '
        'authKey=${authKey == null ? "fresh" : "stored"}');
    final socket = await Socket.connect(dc.ipAddress, dc.port, timeout: const Duration(seconds: 8));
    _ioSocket = IoSocket(socket);
    final obfuscation = tg.Obfuscation.random(false, dc.id);
    final idGenerator = tg.MessageIdGenerator();

    await _ioSocket!.send(obfuscation.preamble);

    if (authKey == null) {
      authKey = await tg.Client.authorize(_ioSocket!, obfuscation, idGenerator);
    }
    // NOTE: when a stored authKey is supplied we must use it as-is. The server
    // never speaks first on an idle connection, so waiting for a message here
    // would always time out and silently mint a brand-new, unauthorized key —
    // discarding the logged-in session and forcing the user to sign in again.

    _client = tg.Client(
      socket: _ioSocket!,
      obfuscation: obfuscation,
      authorizationKey: authKey,
      idGenerator: idGenerator,
    );

    final configResult = await _client!.initConnection<t.Config>(
      apiId: apiId,
      deviceModel: 'iPhone',
      systemVersion: 'iOS 17.0',
      appVersion: '1.0.0',
      systemLangCode: 'en',
      langPack: '',
      langCode: 'en',
      query: const t.HelpGetConfig(),
    ).timeout(Duration(seconds: initTimeoutSec));

    if (configResult.result != null) {
      final config = configResult.result as t.Config;
      _dcs
        ..clear()
        ..addAll(config.dcOptions.map((e) => e as t.DcOption));
    }

    _currentDc = dc;
    _connected = true;
    _streamSub = _client!.stream.listen((event) {
      debugPrint('Telegram event: $event');
    });
  }

  Future<void> connect() async {
    if (_client != null) await disconnect();
    await _doConnect();
    notifyListeners();
  }

  Future<t.Result<t.AuthSentCodeBase>> sendCode(String phoneNumber) async {
    if (_client == null) throw StateError('Not connected. Call connect() first.');
    _phoneNumber = phoneNumber;
    var result = await _client!.auth.sendCode(
      apiId: apiId,
      apiHash: apiHash,
      phoneNumber: phoneNumber,
      settings: const t.CodeSettings(
        allowFlashcall: false,
        currentNumber: true,
        allowAppHash: false,
        allowMissedCall: false,
        allowFirebase: false,
        unknownNumber: false,
      ),
    );
    if (result.error != null && result.error!.errorCode == 303) {
      final msg = result.error!.errorMessage;
      if (msg.startsWith('PHONE_MIGRATE_')) {
        final dcId = int.parse(msg.split('_').last);
        final dc = _dcs.firstWhere((x) => x.id == dcId && !x.ipv6);
        debugPrint('[Connect] PHONE_MIGRATE_$dcId → moving to '
            '${dc.ipAddress}:${dc.port}');
        await disconnect();
        _currentDc = dc;
        await _doConnect();
        result = await _client!.auth.sendCode(
          apiId: apiId,
          apiHash: apiHash,
          phoneNumber: phoneNumber,
          settings: const t.CodeSettings(
            allowFlashcall: false,
            currentNumber: true,
            allowAppHash: false,
            allowMissedCall: false,
            allowFirebase: false,
            unknownNumber: false,
          ),
        );
      }
    }
    if (result.result != null) {
      _sentCode = result.result as t.AuthSentCode;
    }
    return result;
  }

  Future<t.Result<t.AuthAuthorizationBase>> signIn(String code) async {
    if (_client == null) throw StateError('Not connected');
    if (_phoneNumber == null || _sentCode == null) {
      throw StateError('Send code first');
    }
    return _client!.auth.signIn(
      phoneNumber: _phoneNumber!,
      phoneCodeHash: _sentCode!.phoneCodeHash,
      phoneCode: code,
    );
  }

  Future<t.Result<t.AccountPasswordBase>> getPassword() async {
    if (_client == null) throw StateError('Not connected');
    return _client!.account.getPassword();
  }

  Future<t.Result<t.AuthAuthorizationBase>> checkPassword(String password) async {
    if (_client == null) throw StateError('Not connected');
    final pwdResult = await _client!.account.getPassword();
    if (pwdResult.error != null) throw Exception('Failed to get password info');
    final accountPassword = pwdResult.result as t.AccountPassword;
    final pwd = await tg.check2FA(accountPassword, password);
    return _client!.auth.checkPassword(password: pwd);
  }

  Future<void> saveSession() async {
    if (_client == null) return;
    final json = _client!.authorizationKey.toJson();
    await _storage.write(key: _sessionKey, value: jsonEncode(json));
    await _persistDc();
    _authenticated = true;
    // A fresh sign-in may be a different phone number than the one that was
    // remembered, so the cached id must not survive it.
    await ensureAccountKey(force: true);
    notifyListeners();
    unawaited(_fillUploadPool());
  }

  Future<void> _persistDc() async {
    final dc = _currentDc;
    await _storage.write(
      key: _dcKey,
      value: jsonEncode({
        'id': dc.id,
        'ipAddress': dc.ipAddress,
        'port': dc.port,
        'ipv6': dc.ipv6,
      }),
    );
  }

  Future<t.DcOption?> _readStoredDc() async {
    final raw = await _storage.read(key: _dcKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final m = jsonDecode(raw) as Map<String, dynamic>;
      final ip = m['ipAddress'];
      final port = m['port'];
      if (ip is! String || ip.isEmpty || port is! int) return null;
      return t.DcOption(
        id: (m['id'] as num?)?.toInt() ?? 1,
        ipv6: m['ipv6'] == true,
        mediaOnly: false,
        tcpoOnly: false,
        cdn: false,
        static: false,
        thisPortOnly: false,
        ipAddress: ip,
        port: port,
      );
    } catch (e) {
      debugPrint('stored DC unreadable: $e');
      return null;
    }
  }

  Future<void> clearSession() async {
    await _storage.delete(key: _sessionKey);
    await _storage.delete(key: _dcKey);
    _authenticated = false;
    _connected = false;
    _pagedPeer = null;
    await _streamSub?.cancel();
    _client = null;
    await _dropIdleLinks();
    clearThumbnailCache();
    notifyListeners();
  }

  Future<void>? _connecting;

  /// Ensures a usable connection exists, reconnecting from the saved session
  /// when needed. Concurrent callers share a single in-flight attempt.
  /// Throws a user-facing [StateError] when there is no saved session.
  Future<void> ensureConnected({bool force = false}) {
    if (!force && _client != null && _connected) return Future<void>.value();
    final pending = _connecting;
    if (pending != null) return pending;
    final future = _reconnectFromSession().whenComplete(() => _connecting = null);
    _connecting = future;
    return future;
  }

  Future<void> _reconnectFromSession() async {
    final saved = await _storage.read(key: _sessionKey);
    if (saved == null || saved.isEmpty) {
      _authenticated = false;
      notifyListeners();
      throw StateError('Telegram session expired — sign in again');
    }
    await disconnect();
    await _connectWithKey(saved, dc: await _readStoredDc());
    _authenticated = true;
    notifyListeners();
    // disconnect() just dropped the idle links, so the pool is empty now.
    unawaited(_fillUploadPool());
  }

  Future<void> reconnect() => ensureConnected(force: true);

  Future<void>? _uploadChain;
  bool _uploadBusy = false;

  /// Fallback path only: one connection, one upload at a time.
  ///
  /// An upload normally runs on a connection of its own (see
  /// [_openUploadLink]) and never touches this. It is here for the case
  /// where a second connection cannot be opened at all: two uploads
  /// interleaved on one socket is worse than two uploads taking turns,
  /// because the `tg` client hands out a message's seqno *before* it
  /// awaits the pending acks — a request started in that window goes on
  /// the wire with a seqno the server has already seen past, answers
  /// `BAD_MSG_SEQNO`, and the reconnect its retry performs tears down the
  /// other upload's in-flight request. Both then sit in their 60 s
  /// timeout, one part a minute, which is what "only one upload works"
  /// used to look like.
  Future<T> _serialized<T>(Future<T> Function() body) {
    final prev = _uploadChain ?? Future<void>.value();
    final result = prev.then((_) => body());
    _uploadChain = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// Opens the connection one upload will run on: its own socket, session
  /// and seqno counter, built from the auth key the session already has.
  ///
  /// A fresh *session* over an existing auth key is exactly what every
  /// reconnect already does — this one simply stays up for the length of
  /// one file. Nothing an upload sends is sequenced against a sibling's,
  /// and a reconnect inside it replaces only its own socket, so one file
  /// failing can no longer throw away another's in-flight request.
  ///
  /// Throws when no connection can be opened; [uploadToSavedMessages] then
  /// falls back to the shared socket rather than failing the job.
  Future<_UploadLink> _openUploadLink() async {
    final seam = uploadLinkOpener;
    if (seam != null) {
      final fake = await seam();
      _openedUploadConnections++;
      return _UploadLink._(
        dedicated: true,
        client: () => fake,
        reconnect: () async {},
        close: () async {},
      );
    }
    final connected = _client?.authorizationKey;
    final tg.AuthorizationKey authKey;
    if (connected != null) {
      authKey = connected;
    } else {
      final stored = await _storage.read(key: _sessionKey);
      if (stored == null || stored.isEmpty) {
        throw StateError('Telegram session expired — sign in again');
      }
      authKey = tg.AuthorizationKey.fromJson(
          jsonDecode(stored) as Map<String, dynamic>);
    }
    // The live connection already knows its own datacenter; without one,
    // the DC the key was minted on is the only one that can decrypt it.
    final dc = _client != null
        ? _currentDc
        : (await _readStoredDc()) ?? _currentDc;

    IoSocket? socket;
    tg.Client? client;

    Future<tg.Client> open() async {
      final previous = socket;
      socket = null;
      IoSocket? fresh;
      try {
        final raw = await Socket.connect(
          dc.ipAddress,
          dc.port,
          timeout: const Duration(seconds: 8),
        );
        fresh = IoSocket(raw);
        final obfuscation = tg.Obfuscation.random(false, dc.id);
        await fresh.send(obfuscation.preamble);
        final next = tg.Client(
          socket: fresh,
          obfuscation: obfuscation,
          authorizationKey: authKey,
          idGenerator: tg.MessageIdGenerator(),
        );
        // Every connection negotiates its own layer; a socket that never
        // said which one it speaks would be answered with the server's
        // default, which is older than the fields this upload sends.
        await next
            .initConnection<t.Config>(
              apiId: apiId,
              deviceModel: 'iPhone',
              systemVersion: 'iOS 17.0',
              appVersion: '1.0.0',
              systemLangCode: 'en',
              langPack: '',
              langCode: 'en',
              query: const t.HelpGetConfig(),
            )
            .timeout(const Duration(seconds: 20));
        client = next;
        socket = fresh;
        if (previous != null) await previous.close();
        return next;
      } catch (e) {
        if (fresh != null && !identical(fresh, socket)) await fresh.close();
        rethrow;
      }
    }

    try {
      await open();
    } catch (_) {
      client = null;
      rethrow;
    }

    _openedUploadConnections++;
    return _UploadLink._(
      dedicated: true,
      client: () {
        final live = client;
        if (live == null) throw StateError('Not connected');
        return live;
      },
      reconnect: open,
      close: () async {
        final dying = socket;
        socket = null;
        client = null;
        if (dying != null) await dying.close();
      },
    );
  }

  /// The fallback link: the service's own connection. Correct, but
  /// single-file — [_serialized] is what keeps two uploads from
  /// interleaving on it.
  _UploadLink _sharedUploadLink() => _UploadLink._(
        dedicated: false,
        client: () {
          final live = _client;
          if (live == null) throw StateError('Not connected');
          return live;
        },
        reconnect: () => ensureConnected(force: true),
        close: () async {},
      );

  // -------------------------------------------------------------- the pool
  //
  // Telegram cannot carry two uploads on one socket (see [_serialized]), so
  // parallel Telegram uploads need one connection *each*. This pool holds up
  // to [_poolSize] of them, and [_poolSize] tracks the queue's own
  // concurrency setting — "4 at a time" therefore means four sockets, not
  // four jobs taking turns on one.

  /// Connections opened for uploads and currently idle.
  final List<_UploadLink> _idleLinks = [];

  /// Connections handed out to an upload that is still running.
  final Set<_UploadLink> _busyLinks = {};

  /// Callers waiting for a connection because the pool is fully out.
  final List<Completer<_UploadLink>> _linkWaiters = [];

  /// Connections currently being opened, so a burst of uploads cannot all
  /// pass the "is the pool full?" check before any of them registers.
  int _linksOpening = 0;

  int _poolSize = UploadScheduler.defaultConcurrentUploads;

  /// How many upload connections have actually been opened.
  @visibleForTesting
  int get openedUploadConnections => _openedUploadConnections;
  int _openedUploadConnections = 0;

  /// Test seam: performs the "open a socket to Telegram" step without any
  /// network, so a test can watch the pool size itself.
  @visibleForTesting
  Future<tg.Client> Function()? uploadLinkOpener;

  /// Configured pool size — what the drawer's concurrency setting asks for.
  @visibleForTesting
  int get uploadPoolSize => _poolSize;

  /// Connections currently held (idle or handed to an upload).
  @visibleForTesting
  int get openUploadLinks => _idleLinks.length + _busyLinks.length;

  /// Fill the pool up to [_poolSize] right now, rather than waiting for the
  /// next scheduler pump.
  @visibleForTesting
  Future<void> fillPool() => _fillUploadPool();

  /// How many dedicated Telegram connections to keep for uploads.
  ///
  /// Mirrors `UploadScheduler.concurrentUploads`, so whatever the drawer is
  /// set to is exactly how many sockets exist: raising the setting raises
  /// the number of files Telegram can carry at once, lowering it retires the
  /// surplus connections.
  void setUploadPoolSize(int size) {
    final clamped = size < 1 ? 1 : size;
    if (clamped == _poolSize) return;
    _poolSize = clamped;
    while (_idleLinks.length + _busyLinks.length > _poolSize &&
        _idleLinks.isNotEmpty) {
      unawaited(_idleLinks.removeLast().close());
    }
    debugPrint('[Upload] Telegram connection pool sized to $_poolSize');
    // Growing happens in the background: a setting change must never make a
    // caller wait on sockets.
    unawaited(_fillUploadPool());
  }

  /// Opens idle connections until the pool holds [_poolSize] of them.
  ///
  /// Best effort by design: when a connection cannot be opened (no session,
  /// no network) the pool simply stays short and [_acquireUploadLink] falls
  /// back to whatever it can get.
  /// The fill currently in flight. Concurrent callers share it rather than
  /// racing to open the same connections: `setUploadPoolSize` fires a fill
  /// without awaiting it, so a second one arriving straight after must wait
  /// for that one instead of returning while it is still opening sockets.
  Future<void>? _filling;

  Future<void> _fillUploadPool() {
    final running = _filling;
    if (running != null) return running;
    final run = _fillUploadPoolNow().whenComplete(() => _filling = null);
    _filling = run;
    return run;
  }

  Future<void> _fillUploadPoolNow() async {
    while (_idleLinks.length + _busyLinks.length + _linksOpening < _poolSize) {
      _linksOpening++;
      try {
        final link = await _openUploadLink();
        if (_idleLinks.length + _busyLinks.length >= _poolSize) {
          await link.close(); // the pool shrank while this one was opening
          return;
        }
        _idleLinks.add(link);
        // An upload may have queued while the pool was full — a raised
        // setting has to hand it the connection, not sit on it.
        _serviceLinkWaiters();
      } catch (e) {
        debugPrint('[Upload] could not pre-open a Telegram connection: $e');
        return;
      } finally {
        _linksOpening--;
      }
    }
  }

  /// A connection for one upload: an idle one if any is free, a fresh one if
  /// the pool is not yet full, otherwise a wait for the next release.
  ///
  /// Throws only when a connection could not be opened at all; the caller
  /// then falls back to the shared socket.
  Future<_UploadLink> _acquireUploadLink() async {
    while (_idleLinks.isNotEmpty) {
      final link = _idleLinks.removeLast();
      _busyLinks.add(link);
      return link;
    }
    if (_idleLinks.length + _busyLinks.length + _linksOpening < _poolSize) {
      _linksOpening++;
      try {
        final link = await _openUploadLink();
        _busyLinks.add(link);
        return link;
      } finally {
        _linksOpening--;
      }
    }
    final waiter = Completer<_UploadLink>();
    _linkWaiters.add(waiter);
    return waiter.future;
  }

  /// Hands [link] back. [discard] retires it instead — used after an upload
  /// died, where a socket the server has already given up on would only fail
  /// the next file that drew it.
  void _releaseUploadLink(_UploadLink link, {bool discard = false}) {
    _busyLinks.remove(link);
    if (discard) {
      unawaited(link.close());
    } else {
      _idleLinks.add(link);
    }
    // Somebody queued while the pool was full gets first claim on this —
    // serving them before any shrink keeps a lowered setting from closing
    // the very connection an upload is waiting for.
    _serviceLinkWaiters();
    if (_linkWaiters.isNotEmpty) return;
    while (_idleLinks.length + _busyLinks.length > _poolSize &&
        _idleLinks.isNotEmpty) {
      unawaited(_idleLinks.removeLast().close());
    }
  }

  /// Serves whoever is queued on a connection, opening one if there is room.
  void _serviceLinkWaiters() {
    if (_linkWaiters.isEmpty) return;
    if (_idleLinks.isNotEmpty) {
      final link = _idleLinks.removeLast();
      _busyLinks.add(link);
      _linkWaiters.removeAt(0).complete(link);
      return;
    }
    if (_idleLinks.length + _busyLinks.length + _linksOpening >= _poolSize) {
      return; // genuinely full — the next release will come back here
    }
    final waiter = _linkWaiters.removeAt(0);
    _linksOpening++;
    _openUploadLink().then((link) {
      _busyLinks.add(link);
      waiter.complete(link);
    }).catchError((Object e) {
      waiter.completeError(e);
    }).whenComplete(() {
      _linksOpening--;
      _serviceLinkWaiters();
    });
  }

  /// Drops every idle connection. Called when the session goes away: a
  /// socket holding the old auth key is useless after that.
  Future<void> _dropIdleLinks() async {
    final stale = List<_UploadLink>.from(_idleLinks);
    _idleLinks.clear();
    for (final link in stale) {
      try {
        await link.close();
      } catch (_) {}
    }
  }

  /// [shouldAbort] is polled before the file is read and before each
  /// 512 KB part; when it answers yes the upload throws [UploadCancelled]
  /// instead of starting another part. Parts already sent stay on the
  /// server, so a later resume picks up at the first missing one.
  ///
  /// Runs on a connection of its own, so several files go up at once — see
  /// [_openUploadLink]. Only when one cannot be opened does this fall back
  /// to the shared socket, where it queues behind whatever is already on
  /// it and says so in the status.
  Future<t.Result<t.UpdatesBase>> uploadToSavedMessages(
    String filePath, {
    String caption = '',
    void Function(String)? onStatus,
    int videoWidth = 0,
    int videoHeight = 0,
    int videoDuration = 0,
    Uint8List? thumbBytes,
    bool? videoHint,
    bool Function()? shouldAbort,
  }) async {
    onStatus?.call('Connecting…');
    // The account the copy lands in must be known before it lands. Asked
    // once, up front, so two uploads starting together cannot both put a
    // request on the shared socket.
    await ensureAccountKey();

    _UploadLink? link;
    try {
      link = await _acquireUploadLink();
    } catch (e) {
      debugPrint('[Upload] private connection unavailable ($e) — '
          'falling back to the shared socket');
      if (_uploadBusy) onStatus?.call('Waiting for the current upload…');
      return _serialized(() async {
        _uploadBusy = true;
        try {
          await ensureConnected();
          return await _uploadToSavedMessages(
            filePath,
            caption: caption,
            onStatus: onStatus,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            videoDuration: videoDuration,
            thumbBytes: thumbBytes,
            videoHint: videoHint,
            shouldAbort: shouldAbort,
            link: _sharedUploadLink(),
          );
        } finally {
          _uploadBusy = false;
        }
      });
    }

    var discard = false;
    try {
      return await _uploadToSavedMessages(
        filePath,
        caption: caption,
        onStatus: onStatus,
        videoWidth: videoWidth,
        videoHeight: videoHeight,
        videoDuration: videoDuration,
        thumbBytes: thumbBytes,
        videoHint: videoHint,
        shouldAbort: shouldAbort,
        link: link,
      );
    } catch (e) {
      // A cancelled upload did nothing to the socket — only a real failure
      // leaves a connection worth retiring rather than recycling.
      discard = e is! UploadCancelled;
      rethrow;
    } finally {
      _releaseUploadLink(link, discard: discard);
    }
  }

  Future<t.Result<t.UpdatesBase>> _uploadToSavedMessages(
    String filePath, {
    String caption = '',
    void Function(String)? onStatus,
    int videoWidth = 0,
    int videoHeight = 0,
    int videoDuration = 0,
    Uint8List? thumbBytes,
    bool? videoHint,
    bool Function()? shouldAbort,
    required _UploadLink link,
  }) async {
    if (shouldAbort?.call() == true) throw const UploadCancelled();
    final file = File(filePath);
    final fileBytes = await file.readAsBytes();
    final fileName = filePath.split('/').last;
    final fileSize = fileBytes.length;

    // Stable across retries: the server keeps the parts keyed by fileId, so a
    // reconnect can resume at the first missing part instead of starting over
    // at 1/N. randomId stays stable too, so Telegram dedupes a resend of a
    // sendMedia that actually landed before we timed out.
    final fileId = Random().nextInt(1 << 30) + (Random().nextInt(1 << 30) << 30);
    final randomId = Random().nextInt(1 << 31);
    final uploadedParts = <int>{};

    for (int attempt = 0; attempt < 3; attempt++) {
      try {
        if (attempt > 0) {
          onStatus?.call(
              'Reconnecting… (resuming at part ${uploadedParts.length + 1}/'
              '${(fileSize / (512 * 1024)).ceil()})');
          // Only this upload's connection is replaced: a sibling keeps
          // running on the socket it opened for itself.
          await link.reconnect();
        }
        return await _doUploadFile(fileBytes, fileName, fileSize,
            caption: caption,
            onStatus: onStatus,
            videoWidth: videoWidth,
            videoHeight: videoHeight,
            videoDuration: videoDuration,
            thumbBytes: thumbBytes,
            videoHint: videoHint,
            fileId: fileId,
            randomId: randomId,
            uploadedParts: uploadedParts,
            shouldAbort: shouldAbort,
            link: link);
      } catch (e) {
        debugPrint('[Upload] attempt ${attempt + 1} failed: $e');
        if (attempt < 2 && !_isNonRetryable(e)) {
          continue;
        }
        rethrow;
      }
    }
    throw StateError('Upload failed');
  }

  bool _isNonRetryable(Object e) {
    // A pause, not a fault: reconnecting would only start the file over on
    // a queue that is meant to be standing still.
    if (e is UploadCancelled) return true;
    final s = e.toString();
    if (s.contains('AUTH_KEY_UNREGISTERED')) return true;
    if (s.contains('session expired')) return true;
    if (s.contains('Send code first')) return true;
    return false;
  }

  Future<t.Result<t.UpdatesBase>> _doUploadFile(
    Uint8List fileBytes,
    String fileName,
    int fileSize, {
    String caption = '',
    void Function(String)? onStatus,
    int videoWidth = 0,
    int videoHeight = 0,
    int videoDuration = 0,
    Uint8List? thumbBytes,
    bool? videoHint,
    required int fileId,
    required int randomId,
    required Set<int> uploadedParts,
    bool Function()? shouldAbort,
    required _UploadLink link,
  }) async {
    const chunkSize = 512 * 1024;
    const bigFileThreshold = 10 * 1024 * 1024;
    final totalParts = (fileSize / chunkSize).ceil();
    final isBigFile = fileSize > bigFileThreshold;

    for (int i = 0; i < totalParts; i++) {
      // Between parts, never mid-request — same rule as the YouTube side.
      if (shouldAbort?.call() == true) throw const UploadCancelled();
      if (uploadedParts.contains(i)) continue;
      onStatus?.call('Uploading part ${i + 1}/$totalParts…');
      final start = i * chunkSize;
      final end = start + chunkSize > fileSize ? fileSize : start + chunkSize;
      final chunk = fileBytes.sublist(start, end);

      await _saveUploadPart(
        fileId: fileId,
        part: i,
        totalParts: totalParts,
        isBigFile: isBigFile,
        chunk: chunk,
        uploadedParts: uploadedParts,
        onStatus: onStatus,
        link: link,
      );
    }

    final t.InputFileBase inputFile = isBigFile
        ? t.InputFileBig(id: fileId, parts: totalParts, name: fileName)
        : t.InputFile(id: fileId, parts: totalParts, name: fileName, md5Checksum: '');

    final ext = fileName.split('.').last.toLowerCase();
    final extIsVideo = _videoMimeTypes.containsKey(ext);
    final isImage = _imageMimeTypes.containsKey(ext);
    // The caller knows an asset is a video even when its extension is one we
    // do not list. Falling through to the generic document branch would put
    // it in the chat's Files tab with no player, which is exactly how a
    // correctly-typed video ends up "unplayable".
    final isVideo = extIsVideo || videoHint == true;

    late t.InputMediaBase media;
    if (isVideo) {
      media = t.InputMediaUploadedDocument(
        nosoundVideo: false,
        forceFile: false,
        spoiler: false,
        file: inputFile,
        thumb: await _uploadThumb(thumbBytes, onStatus: onStatus, link: link),
        mimeType: _videoMimeTypes[ext] ?? 'video/mp4',
        attributes: [
          t.DocumentAttributeVideo(
            roundMessage: false,
            supportsStreaming: true,
            nosound: false,
            duration: videoDuration.toDouble(),
            w: videoWidth,
            h: videoHeight,
          ),
          t.DocumentAttributeFilename(fileName: fileName),
        ],
      );
    } else if (isImage && !isBigFile) {
      // inputMediaUploadedPhoto accepts InputFile only. Over 10MB Telegram
      // requires saveBigFilePart → InputFileBig, which cannot be a photo
      // upload, so a larger image has to travel as a document.
      media = t.InputMediaUploadedPhoto(
        spoiler: false,
        livePhoto: false,
        file: inputFile as t.InputFile,
      );
    } else {
      media = t.InputMediaUploadedDocument(
        nosoundVideo: false,
        forceFile: isImage,
        spoiler: false,
        file: inputFile,
        thumb: await _uploadThumb(thumbBytes, onStatus: onStatus, link: link),
        mimeType: isImage
            ? _imageMimeTypes[ext]!
            : 'application/octet-stream',
        attributes: [
          t.DocumentAttributeFilename(fileName: fileName),
        ],
      );
    }

    onStatus?.call('Sending to Telegram…');
    final sendResult = await link.client.messages.sendMedia(
      peer: const t.InputPeerSelf(),
      media: media,
      message: caption,
      randomId: randomId,
      silent: true,
      background: false,
      clearDraft: false,
      noforwards: false,
      updateStickersetsOrder: false,
      invertMedia: false,
      allowPaidFloodskip: false,
    ).timeout(const Duration(seconds: 60));

    if (sendResult.error != null) {
      throw Exception('Telegram ${sendResult.error!.errorCode}: ${sendResult.error!.errorMessage}');
    }

    return sendResult;
  }

  /// Telegram never builds a preview for an uploaded document: official
  /// clients always send a JPEG frame alongside the video, and without one
  /// the message arrives with no thumbnail and no playable preview in the
  /// Telegram app. The frame travels as its own single-part file upload.
  ///
  /// Returns null — rather than failing the whole send — when there is no
  /// frame to send or the bytes are over the API's ~200 KB thumb budget,
  /// because a missing preview only costs a preview.
  Future<t.InputFileBase?> _uploadThumb(
    Uint8List? bytes, {
    void Function(String)? onStatus,
    required _UploadLink link,
  }) async {
    if (bytes == null || bytes.isEmpty) return null;
    const maxThumbBytes = 190 * 1024;
    if (bytes.length > maxThumbBytes) {
      debugPrint(
          '[Upload] thumb is ${bytes.length} B, over the $maxThumbBytes B '
          'budget — sending without a preview');
      return null;
    }

    final thumbFileId =
        Random().nextInt(1 << 30) + (Random().nextInt(1 << 30) << 30);
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        if (attempt > 0) {
          onStatus?.call('Reconnecting… (thumbnail)');
          // Only this upload's connection is replaced: a sibling upload is
          // mid-part on its own socket and must not be torn down by ours.
          await link.reconnect();
        }
        // Read through the link, not `_client`: the thumbnail belongs to the
        // same file as the video it previews, so it has to travel on the
        // socket that upload owns.
        final client = link.client;
        final res = await client.upload
            .saveFilePart(
              fileId: thumbFileId,
              filePart: 0,
              bytes: Uint8List.fromList(bytes),
            )
            .timeout(const Duration(seconds: 30));
        if (res.error != null) {
          throw Exception('thumbnail upload failed: ${res.error}');
        }
        if (res.result == null || !res.result!.value) {
          throw Exception('thumbnail upload rejected by the server');
        }
        return t.InputFile(
          id: thumbFileId,
          parts: 1,
          name: 'thumb.jpg',
          md5Checksum: '',
        );
      } catch (e) {
        debugPrint('[Upload] thumbnail attempt ${attempt + 1} failed: $e');
        if (_isNonRetryable(e)) rethrow;
      }
    }
    debugPrint('[Upload] thumbnail gave up after 3 attempts');
    return null;
  }

  /// Uploads one chunk, retrying with a forced reconnect on timeout/socket
  /// errors. A part is only marked done once the server confirms it, so a
  /// resume starts at the first missing part instead of part 1.
  Future<void> _saveUploadPart({
    required int fileId,
    required int part,
    required int totalParts,
    required bool isBigFile,
    required Uint8List chunk,
    required Set<int> uploadedParts,
    void Function(String)? onStatus,
    required _UploadLink link,
  }) async {
    Object? last;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        if (attempt > 0) {
          onStatus?.call('Reconnecting… (part ${part + 1}/$totalParts)');
          // Only this upload's connection is replaced — see the note in
          // [_uploadThumb]. Forcing the *shared* connection down here used
          // to tear the wire out from under every other upload in flight.
          await link.reconnect();
        }
        // Through the link, not `_client`: parts sent on the shared socket
        // interleave with a sibling's and come back BAD_MSG_SEQNO, which is
        // exactly the "only one upload works" stall.
        final client = link.client;

        final bytes = Uint8List.fromList(chunk);
        final result = isBigFile
            ? await client.upload
                .saveBigFilePart(
                  fileId: fileId,
                  filePart: part,
                  fileTotalParts: totalParts,
                  bytes: bytes,
                )
                .timeout(const Duration(seconds: 60))
            : await client.upload
                .saveFilePart(
                  fileId: fileId,
                  filePart: part,
                  bytes: bytes,
                )
                .timeout(const Duration(seconds: 60));

        if (result.error != null) {
          throw Exception('Upload failed at part $part: ${result.error}');
        }
        if (result.result == null || !result.result!.value) {
          throw Exception('Upload failed at part $part: server rejected part');
        }
        uploadedParts.add(part);
        return;
      } catch (e) {
        last = e;
        debugPrint(
            '[Upload] part ${part + 1}/$totalParts attempt ${attempt + 1} failed: $e');
        if (_isNonRetryable(e)) rethrow;
      }
    }
    throw last ?? StateError('Upload failed at part $part');
  }

  List<SavedMessageItem> _lastFetchedMessages = [];
  int _syncGeneration = 0;
  bool _hasSyncedMessages = false;

  /// Bumped on every successful history fetch. Listeners use it to know that
  /// a fresh sync happened without having to diff the message list themselves.
  int get syncGeneration => _syncGeneration;

  /// True once at least one history fetch has succeeded in this run.
  bool get hasSynced => _hasSyncedMessages;

  // Scroll-batched grid state (see [startPagedSync] / [loadMorePaged]).
  // The Telegram page shows one batch of [pagedBatchSize] tiles at a time
  // and asks for the next only when the user reaches the bottom, so the
  // merged list, each filter's offset and each tab's round-robin position
  // all have to outlive a single call.
  final Map<int, SavedMessageItem> _pagedById = {};

  /// Ids ever absorbed into the paged grid. Kept even when an item is
  /// deleted, so a page that was already in flight when the delete happened
  /// cannot put the dead message back on screen.
  final Set<int> _pagedSeen = {};
  final Map<_PagedSource, _PagedCursor> _pagedCursors = {};
  final Map<TelegramTab, int> _pagedRotation = {};

  /// Resolved Saved Messages peer, kept so a batch of pages costs one
  /// lookup instead of one per filter. Dropped with the session.
  t.InputPeerBase? _pagedPeer;

  /// Everything the grid can show: a walk through history plus one
  /// server-side filter query per media category, merged by message id.
  ///
  /// The walk on its own is not enough. It only ever hands back what the
  /// server is willing to page to, and in a chat whose newest messages are
  /// all videos — which is exactly what this app fills Saved Messages with —
  /// the photos and files sit thousands of messages deeper, past wherever
  /// that walk stops. So each tab's media is also asked for directly with
  /// `messages.search`, the same query official clients use to fill a media
  /// tab: the photos query returns photos no matter how many videos were
  /// sent after them.
  ///
  /// [onPage] fires with the merged, newest-first list after every page of
  /// every source, so the grid fills in while the rest is still coming down.
  Future<List<SavedMessageItem>> getSavedMessages({
    int pageSize = 100,
    int maxMessages = 20000,
    void Function(List<SavedMessageItem> soFar)? onPage,
  }) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        await ensureConnected(force: attempt > 0);
        final peer = await _resolveSelfPeer();
        final byId = <int, SavedMessageItem>{};

        void publish() {
          final list = _sortedNewestFirst(byId.values);
          _lastFetchedMessages = list;
          onPage?.call(list);
        }

        void absorb(List<SavedMessageItem> items) {
          var added = false;
          for (final item in items) {
            if (byId.containsKey(item.id)) continue;
            byId[item.id] = item;
            added = true;
          }
          if (added) publish();
        }

        // The two tabs that come up empty today are asked for first, so a
        // photo or file lands on screen within a request or two instead of
        // after the whole history walk — then the walk streams the rest in.
        final categories = <MapEntry<String, t.MessagesFilterBase>>[
          MapEntry('photos', const t.InputMessagesFilterPhotos()),
          MapEntry('files', const t.InputMessagesFilterDocument()),
          MapEntry('music', const t.InputMessagesFilterMusic()),
          MapEntry('voice', const t.InputMessagesFilterVoice()),
          MapEntry('gifs', const t.InputMessagesFilterGif()),
          MapEntry('videos', const t.InputMessagesFilterVideo()),
        ];

        // A refused filter only costs that category while anything at all
        // came back; the first failure is remembered so a load that got
        // nothing at all can still end in an error the page can show.
        Object? firstError;

        Future<void> runCategory(MapEntry<String, t.MessagesFilterBase> c) async {
          try {
            await _searchFiltered(
              c.value,
              peer: peer,
              pageSize: pageSize,
              maxMessages: maxMessages,
              onPage: absorb,
            );
          } catch (e) {
            debugPrint('[TG] ${c.key} search failed: $e');
            firstError ??= e;
          }
        }

        // Photos and files first — those are the tabs the walk misses.
        for (final category in categories.take(2)) {
          await runCategory(category);
        }

        // Photos and files are already in hand at this point, so a walk that
        // fails half way through shows what was gathered instead of wiping
        // the grid — except for a dead session, which is worth failing the
        // whole load over so the reauthenticate prompt can appear.
        try {
          await _fetchSavedMessages(
            peer: peer,
            pageSize: pageSize,
            maxMessages: maxMessages,
            onPage: absorb,
          );
        } catch (e) {
          if (_isNonRetryable(e)) rethrow;
          debugPrint('[TG] history walk failed: $e');
          firstError ??= e;
        }

        // Everything else fills in behind the walk.
        for (final category in categories.skip(2)) {
          await runCategory(category);
        }

        if (byId.isEmpty && firstError != null) throw firstError!;

        final msgs = _sortedNewestFirst(byId.values);
        _lastFetchedMessages = msgs;
        _hasSyncedMessages = true;
        _syncGeneration++;
        // A refresh is the user telling us the current tiles are wrong, so
        // give the ones that came back empty another chance.
        clearFailedThumbnails();
        notifyListeners();
        return msgs;
      } catch (e) {
        if (attempt == 0 && !_isNonRetryable(e)) {
          continue;
        }
        rethrow;
      }
    }
    throw StateError('Failed to get saved messages');
  }

  static List<SavedMessageItem> _sortedNewestFirst(
          Iterable<SavedMessageItem> items) =>
      items.toList()
        ..sort((a, b) {
          final byDate = b.date.compareTo(a.date);
          // Two messages can share a second; a stable tie-break keeps the
          // grid from reshuffling between publishes of the same data.
          return byDate != 0 ? byDate : b.id.compareTo(a.id);
        });

  /// Pages one media category with `messages.search`: an empty query and a
  /// type filter is how a client asks "give me the photos in this chat" and
  /// gets them straight from the newest, without walking past everything
  /// else first.
  Future<void> _searchFiltered(
    t.MessagesFilterBase filter, {
    t.InputPeerBase? peer,
    int pageSize = 100,
    int maxMessages = 20000,
    void Function(List<SavedMessageItem> soFar)? onPage,
  }) async {
    final target = peer ?? await _resolveSelfPeer();
    final collected = <SavedMessageItem>[];
    final seen = <int>{};
    var offsetId = 1 << 30;

    while (collected.length < maxMessages) {
      final limit = (maxMessages - collected.length).clamp(1, pageSize);
      final page = await _searchPage(filter,
          peer: target, offsetId: offsetId, limit: limit);
      if (page.items.isEmpty) break;

      var added = 0;
      for (final item in page.items) {
        if (seen.add(item.id)) {
          collected.add(item);
          added++;
        }
      }
      if (added > 0) onPage?.call(List<SavedMessageItem>.of(collected));
      if (page.nextOffsetId == null) break;
      offsetId = page.nextOffsetId!;
    }
  }

  /// One `messages.search` round trip: a single page of one media filter,
  /// newest first. The full history fetch and the scroll-batched grid both
  /// page off this, so the offset, stop and dead-session rules live in
  /// exactly one place.
  ///
  /// A null `nextOffsetId` on the result means the filter has nothing left
  /// to give from [offsetId] onwards.
  Future<_SearchPage> _searchPage(
    t.MessagesFilterBase filter, {
    t.InputPeerBase? peer,
    int offsetId = 1 << 30,
    int limit = 50,
    bool afterFloodWait = false,
  }) async {
    final target = peer ?? await _resolveSelfPeer();
    final res = await _client!.messages.search(
      peer: target,
      q: '',
      fromId: null,
      savedPeerId: null,
      savedReaction: null,
      topMsgId: null,
      filter: filter,
      minDate: DateTime(1970),
      maxDate: DateTime(2100),
      offsetId: offsetId,
      addOffset: 0,
      limit: limit,
      maxId: 0,
      minId: 0,
      hash: 0,
    ).timeout(const Duration(seconds: 20));
    if (res.error != null) {
      final err = res.error;
      if (err != null &&
          err.errorCode == 401 &&
          err.errorMessage == 'AUTH_KEY_UNREGISTERED') {
        debugPrint('Auth key unregistered — clearing session');
        await clearSession();
        throw StateError('AUTH_KEY_UNREGISTERED');
      }
      // The server throttles how often one account may run a search, and
      // this grid pages several filters back to back. A short throttle is
      // cheaper than a failed batch: sit out the requested seconds and ask
      // once more. Anything longer than [_maxFloodWaitSeconds] surfaces
      // as an error instead of holding the progress bar hostage.
      final flood = err == null
          ? null
          : int.tryParse(RegExp(r'FLOOD_(?:PREMIUM_)?WAIT_(\d+)')
                  .firstMatch(err.errorMessage)
                  ?.group(1) ??
              '');
      if (flood != null && flood <= _maxFloodWaitSeconds && !afterFloodWait) {
        debugPrint('[TG] search throttled — waiting ${flood + 1}s, then retrying');
        await Future<void>.delayed(Duration(seconds: flood + 1));
        return _searchPage(
          filter,
          peer: peer,
          offsetId: offsetId,
          limit: limit,
          afterFloodWait: true,
        );
      }
      throw Exception('Search failed: ${res.error}');
    }

    final base = res.result;
    final count = _totalCount(base);
    final raw = _rawMessages(base);
    if (raw.isEmpty) return _SearchPage(const [], null, count);

    int? lowest;
    for (final m in raw) {
      final id = m is t.Message
          ? m.id
          : m is t.MessageEmpty
              ? m.id
              : null;
      if (id != null && (lowest == null || id < lowest)) lowest = id;
    }
    // No movement past the previous offset means the server has nothing
    // more to hand over; an empty page is how a caller's loop stops.
    if (lowest == null || lowest >= offsetId) {
      return _SearchPage(const [], null, count);
    }
    return _SearchPage(
      _parseMessagesBase(base),
      raw.length < limit ? null : lowest,
      count,
    );
  }

  /// The server's total for a filtered search, when the response carried
  /// one. `messages.messages` — everything fit in one page — has no count,
  /// and the caller then falls back to what has actually been loaded.
  static int? _totalCount(t.MessagesMessagesBase? base) {
    if (base is t.MessagesMessagesSlice) return base.count;
    if (base is t.MessagesChannelMessages) return base.count;
    return null;
  }

  /// How many messages one grid batch holds. The page asks for the next
  /// batch only once the user has scrolled to the bottom.
  static const int pagedBatchSize = 50;

  /// The longest `FLOOD_WAIT` one page request will sit through before it
  /// gives up and lets the page show its error banner. Short waits are
  /// routine — a grid that pages several filters in a row trips the
  /// server's search throttle — so paying them off keeps the batch alive.
  static const int _maxFloodWaitSeconds = 15;

  /// Pause between two search requests of the same burst. The server
  /// throttles rapid searches; a breath in between costs a fraction of a
  /// second and avoids paying a multi-second FLOOD_WAIT later.
  static const Duration _searchPacing = Duration(milliseconds: 250);

  /// Same ceiling the full fetch applies per filter: a source stops being
  /// paged once it has handed over this many messages.
  static const int _pagedMaxPerSource = 20000;

  /// Which filters each grid tab pages through, in round-robin order.
  ///
  /// The document filter rides along with Videos and Photos as well as
  /// Files: Telegram only flags a document as a video from the MIME type it
  /// receives, so an old `video/mov` upload lives in the document filter —
  /// and photos sent as file do too, which is how they reach the Photos tab.
  /// [pagedTotal] deliberately reads its own map: which filters a tab
  /// *loads from* is a loading concern and must not be added into its count.
  static const Map<TelegramTab, List<_PagedSource>> _tabSources = {
    TelegramTab.videos: [_PagedSource.videos, _PagedSource.documents],
    TelegramTab.photos: [_PagedSource.photos, _PagedSource.documents],
    TelegramTab.files: [
      _PagedSource.documents,
      _PagedSource.music,
      _PagedSource.voice,
      _PagedSource.gifs,
    ],
  };

  /// The filters whose server-side counts add up to a tab's total.
  ///
  /// Telegram's media filters partition a chat's documents, so the sum is
  /// the tab's real size. Photos cannot count the images sent as file — the
  /// document filter does not split them out — so the page floors every
  /// total with what has actually loaded and the number climbs as those
  /// are discovered.
  static const Map<TelegramTab, List<_PagedSource>> _tabCountSources = {
    TelegramTab.videos: [_PagedSource.videos],
    TelegramTab.photos: [_PagedSource.photos],
    TelegramTab.files: [
      _PagedSource.documents,
      _PagedSource.music,
      _PagedSource.voice,
      _PagedSource.gifs,
    ],
  };

  /// First batch for the grid: one page of every media filter, newest
  /// first. The page calls this on open and on a pull-to-refresh; deeper
  /// pages arrive one at a time through [loadMorePaged] as the user
  /// scrolls, so opening the page costs a handful of requests instead of
  /// the hundreds a full history walk used to fire.
  ///
  /// [onPage] fires with the merged, newest-first list after every source's
  /// first page, so each tab fills in as soon as its own filter answers.
  Future<List<SavedMessageItem>> startPagedSync({
    void Function(List<SavedMessageItem> soFar)? onPage,
  }) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        await ensureConnected(force: attempt > 0);
        _pagedById.clear();
        _pagedSeen.clear();
        _pagedCursors.clear();
        _pagedPeer = null;
        for (final tab in TelegramTab.values) {
          _pagedRotation[tab] = 0;
        }
        final peer = await _resolveSelfPeer();
        _pagedPeer = peer;

        // A refused filter only costs that category while anything at all
        // came back; the first failure is remembered so a load that got
        // nothing can still end in an error the page can show. Sources
        // that fail here are retried later — their cursor never marked
        // exhausted, the tab's round-robin walks back into them.
        Object? firstError;
        final sources = _PagedSource.values;
        for (var i = 0; i < sources.length; i++) {
          if (i > 0) await Future<void>.delayed(_searchPacing);
          final source = sources[i];
          try {
            await _advancePagedSource(source, peer);
            onPage?.call(_pagedList());
          } catch (e) {
            debugPrint('[TG] paged ${source.name} page failed: $e');
            firstError ??= e;
          }
        }

        if (_pagedById.isEmpty && firstError != null) throw firstError;

        _lastFetchedMessages = _pagedList();
        _hasSyncedMessages = true;
        _syncGeneration++;
        // A refresh is the user telling us the current tiles are wrong, so
        // give the ones that came back empty another chance.
        clearFailedThumbnails();
        notifyListeners();
        return _pagedList();
      } catch (e) {
        if (attempt == 0 && !_isNonRetryable(e)) continue;
        rethrow;
      }
    }
    throw StateError('Failed to get saved messages');
  }

  /// The next batch for one tab: advances that tab's filters by one page
  /// each, round-robin, so a batch is never the whole history. A step that
  /// does not move this tab — the shared document filter answering for
  /// another tab — is followed by the next source within the same batch,
  /// so every scroll still brings this tab roughly one batch of new tiles.
  /// Only the page's scroll gate should call this.
  ///
  /// Returns the merged grid list (only what has been paged so far — a
  /// background full fetch must not make the grid jump past its batches).
  Future<List<SavedMessageItem>> loadMorePaged(TelegramTab tab) async {
    final sources = _tabSources[tab]!;
    var peer = _pagedPeer;
    if (peer == null) {
      peer = _pagedPeer = await _resolveSelfPeer();
    }
    final before = _pagedTabCount(tab);

    // One refused page costs that source only — its cursor never moved,
    // so the next scroll tries it again. Only when nothing at all came
    // back does the batch fail as a whole and the page show its banner.
    Object? firstError;
    var fetched = false;
    for (var i = 0; i < sources.length; i++) {
      final index = (_pagedRotation[tab] ?? 0) % sources.length;
      _pagedRotation[tab] = index + 1;
      final source = sources[index];
      final cursor = _pagedCursors[source];
      if (cursor != null && cursor.exhausted) continue;
      if (fetched) await Future<void>.delayed(_searchPacing);
      try {
        await _advancePagedSource(source, peer);
        fetched = true;
      } catch (e) {
        debugPrint('[TG] paged ${source.name} batch page failed: $e');
        firstError ??= e;
      }
      if (_pagedTabCount(tab) - before >= pagedBatchSize) break;
    }
    if (!fetched && firstError != null) throw firstError;

    _absorbIntoLastFetched(_pagedById.values);
    return _pagedList();
  }

  /// Whether [tab] has any filter left to page through — the page's signal
  /// that reaching the bottom is worth asking for another batch.
  bool pagedHasMore(TelegramTab tab) {
    for (final source in _tabSources[tab]!) {
      final cursor = _pagedCursors[source];
      if (cursor == null || !cursor.exhausted) return true;
    }
    return false;
  }

  /// The server's total for [tab]'s own filters: the number behind the
  /// count in the folder row. Null until the first page of any of those
  /// filters has come back, in which case the caller shows what is loaded.
  int? pagedTotal(TelegramTab tab) {
    int? total;
    for (final source in _tabCountSources[tab]!) {
      final count = _pagedCursors[source]?.count;
      if (count == null) continue;
      total = (total ?? 0) + count;
    }
    return total;
  }

  /// One filter's next page into the merged grid state.
  Future<void> _advancePagedSource(_PagedSource source, t.InputPeerBase peer) async {
    final cursor = _pagedCursors.putIfAbsent(source, () => _PagedCursor());
    await ensureConnected();
    final page = await _searchPage(source.filter,
        peer: peer, offsetId: cursor.offsetId, limit: pagedBatchSize);

    cursor.count ??= page.count;
    for (final item in page.items) {
      if (_pagedSeen.add(item.id)) {
        _pagedById[item.id] = item;
      }
    }
    cursor.collected += page.items.length;
    if (page.nextOffsetId == null || cursor.collected >= _pagedMaxPerSource) {
      cursor.exhausted = true;
    } else {
      cursor.offsetId = page.nextOffsetId!;
    }
  }

  List<SavedMessageItem> _pagedList() => _sortedNewestFirst(_pagedById.values);

  /// How many tiles the merged grid currently holds for [tab] — the
  /// fallback behind the folder-row count until a server total arrives,
  /// and the size a batch has to grow by before it stops paging.
  int _pagedTabCount(TelegramTab tab) {
    var n = 0;
    for (final item in _pagedById.values) {
      switch (tab) {
        case TelegramTab.videos:
          if (item.mediaType == SavedMediaType.video) n++;
        case TelegramTab.photos:
          if (item.mediaType == SavedMediaType.photo) n++;
        case TelegramTab.files:
          if (item.mediaType == SavedMediaType.document ||
              item.mediaType == SavedMediaType.audio) n++;
      }
    }
    return n;
  }

  /// Folds the paged grid into the cached history without dropping anything
  /// a full `getSavedMessages` walk put there: badge checks and the stream
  /// server look items up by id in this list, so between refreshes it may
  /// only grow.
  void _absorbIntoLastFetched(Iterable<SavedMessageItem> items) {
    final byId = <int, SavedMessageItem>{
      for (final m in _lastFetchedMessages) m.id: m,
    };
    for (final item in items) {
      byId[item.id] = item;
    }
    _lastFetchedMessages = _sortedNewestFirst(byId.values);
  }

  Future<t.InputPeerBase> _resolveSelfPeer() async {
    final usersResult = await _client!.users.getUsers(id: [
      const t.InputUserSelf(),
    ]);
    if (usersResult.error != null || usersResult.result == null) {
      return t.InputPeerSelf();
    }
    final users = usersResult.result as t.Vector<t.UserBase>;
    for (final u in users.items) {
      if (u is t.User) {
        return t.InputPeerUser(userId: u.id, accessHash: u.accessHash ?? 0);
      }
    }
    return t.InputPeerSelf();
  }

  /// Walks history backwards with `offsetId` until it runs out or
  /// [maxMessages] is reached. Each page's ids are deduped against what is
  /// already collected, so a server that overlaps two pages can never put the
  /// same message in the grid twice.
  Future<List<SavedMessageItem>> _fetchSavedMessages({
    t.InputPeerBase? peer,
    int pageSize = 100,
    int maxMessages = 20000,
    void Function(List<SavedMessageItem> soFar)? onPage,
  }) async {
    final chat = peer ?? await _resolveSelfPeer();
    final collected = <SavedMessageItem>[];
    final seen = <int>{};
    var offsetId = 1 << 30;
    // `getHistory` is not always allowed on this peer; the first failure
    // switches every following page to `getSavedHistory` rather than paying
    // for the same error on every request.
    var useSavedHistory = false;

    while (collected.length < maxMessages) {
      final limit = (maxMessages - collected.length).clamp(1, pageSize);
      t.MessagesMessagesBase? base;

      if (!useSavedHistory) {
        final historyResult = await _client!.messages.getHistory(
          peer: chat,
          offsetId: offsetId,
          offsetDate: DateTime(1970),
          addOffset: 0,
          limit: limit,
          maxId: 0,
          minId: 0,
          hash: 0,
        );
        if (historyResult.error == null) {
          base = historyResult.result;
        } else {
          debugPrint('getHistory failed: ${historyResult.error}');
          final err = historyResult.error;
          if (err != null &&
              err.errorCode == 401 &&
              err.errorMessage == 'AUTH_KEY_UNREGISTERED') {
            debugPrint('Auth key unregistered — clearing session');
            await clearSession();
            throw StateError('AUTH_KEY_UNREGISTERED');
          }
          useSavedHistory = true;
        }
      }

      if (useSavedHistory) {
        final savedResult = await _client!.messages.getSavedHistory(
          peer: chat,
          offsetId: offsetId,
          offsetDate: DateTime(1970),
          addOffset: 0,
          limit: limit,
          maxId: 0,
          minId: 0,
          hash: 0,
        );
        if (savedResult.error != null) {
          throw Exception('Failed to get messages: ${savedResult.error}');
        }
        base = savedResult.result;
      }

      final raw = _rawMessages(base);
      if (raw.isEmpty) break;

      // The next page starts below the lowest id of this one. No progress
      // means the server is repeating itself — stop rather than loop.
      int? lowest;
      for (final m in raw) {
        final id = m is t.Message
            ? m.id
            : m is t.MessageEmpty
                ? m.id
                : null;
        if (id != null && (lowest == null || id < lowest)) lowest = id;
      }
      if (lowest == null || lowest >= offsetId) break;

      var added = 0;
      for (final item in _parseMessagesBase(base)) {
        if (seen.add(item.id)) {
          collected.add(item);
          added++;
        }
      }
      debugPrint(
          'history page: ${raw.length} raw, +$added (total ${collected.length})');
      if (added > 0) onPage?.call(List<SavedMessageItem>.of(collected));

      // A short page is the end of history.
      if (raw.length < limit) break;
      offsetId = lowest;
    }
    return collected;
  }

  List<SavedMessageItem> _parseMessagesBase(t.MessagesMessagesBase? base) {
    final items = <SavedMessageItem>[];
    if (base == null) return items;
    if (base is t.MessagesMessages) {
      debugPrint('getSavedHistory: MessagesMessages count=${base.messages.length}');
      items.addAll(_parseMessages(base.messages));
    } else if (base is t.MessagesMessagesSlice) {
      debugPrint('getSavedHistory: MessagesMessagesSlice count=${base.messages.length}');
      items.addAll(_parseMessages(base.messages));
    } else if (base is t.MessagesChannelMessages) {
      debugPrint('getSavedHistory: MessagesChannelMessages count=${base.messages.length}');
      items.addAll(_parseMessages(base.messages));
    } else if (base is t.MessagesMessagesNotModified) {
      debugPrint('getSavedHistory: MessagesMessagesNotModified count=${base.count}');
    } else {
      debugPrint('getSavedHistory: unknown type ${base.runtimeType}');
    }
    return items;
  }

  /// Raw message vector for any `messages.*` result, including entries that
  /// [_parseMessages] would drop (service messages, `messageEmpty`).
  static List<t.MessageBase> _rawMessages(t.MessagesMessagesBase? base) {
    if (base is t.MessagesMessages) return base.messages;
    if (base is t.MessagesMessagesSlice) return base.messages;
    if (base is t.MessagesChannelMessages) return base.messages;
    return const [];
  }

  /// Pulls the id of the message that [uploadToSavedMessages] just created so
  /// the upload queue can later tell whether that copy still exists.
  static int? extractSentMessageId(t.Result<t.UpdatesBase> result) {
    final updates = result.result;
    if (updates == null) return null;
    if (updates is t.UpdateShortSentMessage) return updates.id;
    if (updates is t.UpdateShort) return _idFromUpdate(updates.update);
    if (updates is t.Updates) {
      for (final u in updates.updates) {
        final id = _idFromUpdate(u);
        if (id != null) return id;
      }
    }
    return null;
  }

  static int? _idFromUpdate(t.UpdateBase update) {
    if (update is t.UpdateNewMessage) {
      final m = update.message;
      if (m is t.Message) return m.id;
      if (m is t.MessageEmpty) return m.id;
    }
    return null;
  }

  /// Checks which uploaded copies still exist in Telegram.
  ///
  /// Returns null when nothing could be verified at all — no session, no
  /// connection — so the caller can keep its previous answer instead of
  /// wiping it. Never reports an upload as deleted without positive evidence.
  Future<TelegramUploadVerdict?> verifyUploads(
      List<TelegramUploadProbe> probes) async {
    final present = <String>{};
    final absent = <String>{};
    if (probes.isEmpty) {
      return TelegramUploadVerdict(present: present, absent: absent);
    }
    if (!_authenticated) return null;
    try {
      await ensureConnected();
    } catch (e) {
      debugPrint('verifyUploads: not connected: $e');
      return null;
    }

    // Message ids are always re-checked against Telegram itself. The history
    // window cached from the Telegram page can be arbitrarily old, so "it was
    // in the last fetch" says nothing about whether it is still there — and
    // that staleness is exactly what left deleted uploads wearing the badge.
    // The one exception is a caption we just fetched, which is positive
    // evidence of life.
    final byId = <String, int>{};
    final titleProbes = <TelegramUploadProbe>[];
    for (final p in probes) {
      final id = p.messageId;
      if (id != null) {
        byId[p.key] = id;
      } else if (p.title != null && p.title!.trim().isNotEmpty) {
        if (_captionMatchesFetched(p.title!)) {
          present.add(p.key);
        } else {
          titleProbes.add(p);
        }
      }
    }

    if (byId.isNotEmpty) {
      const chunkSize = 100;
      final ids = byId.values.toList();
      for (var start = 0; start < ids.length; start += chunkSize) {
        final end =
            start + chunkSize > ids.length ? ids.length : start + chunkSize;
        final chunk = ids.sublist(start, end);
        final alive = <int>{};
        try {
          final res = await _client!.messages
              .getMessages(
                id: [for (final id in chunk) t.InputMessageID(id: id)],
              )
              .timeout(const Duration(seconds: 20));
          if (res.error != null || res.result == null) {
            // A failed probe is not proof of deletion; drop this round's
            // id results rather than wiping out a correct earlier answer.
            debugPrint('verifyUploads getMessages: ${res.error}');
            continue;
          }
          for (final m in _rawMessages(res.result)) {
            if (m is t.Message) alive.add(m.id);
          }
        } catch (e) {
          debugPrint('verifyUploads getMessages failed: $e');
          continue;
        }
        for (final e in byId.entries) {
          if (!chunk.contains(e.value)) continue;
          if (alive.contains(e.value)) {
            present.add(e.key);
          } else {
            // Telegram answers with `messageEmpty` for an id that no longer
            // resolves — that is the positive evidence we were missing.
            absent.add(e.key);
          }
        }
      }
    }

    if (titleProbes.isNotEmpty) {
      t.InputPeerBase peer;
      try {
        peer = await _resolveSelfPeer();
      } catch (e) {
        debugPrint('verifyUploads peer failed: $e');
        peer = const t.InputPeerSelf();
      }
      for (final p in titleProbes) {
        // Prefer the UUID tag when the probe carries one: eight hex
        // characters are effectively unique in Saved Messages, where a date
        // title will match several uploads.
        final tag = MediaIndex.parseTag(p.title!);
        final needle = (tag ?? MediaIndex.stripTag(p.title!)).trim();
        if (needle.isEmpty) continue;
        try {
          final res = await _client!.messages
              .search(
                peer: peer,
                q: needle,
                fromId: null,
                savedPeerId: null,
                savedReaction: null,
                topMsgId: null,
                filter: const t.InputMessagesFilterEmpty(),
                minDate: DateTime(1970),
                maxDate: DateTime(2100),
                offsetId: 0,
                addOffset: 0,
                limit: 10,
                maxId: 0,
                minId: 0,
                hash: 0,
              )
              .timeout(const Duration(seconds: 15));
          if (res.error != null || res.result == null) {
            debugPrint('verifyUploads search "$needle": ${res.error}');
            continue;
          }
          // Search is fuzzy: "something matched" is not evidence that *this*
          // upload still exists, so the caption has to actually be there.
          final alive = _rawMessages(res.result).any((m) {
            final text = m is t.Message ? m.message.trim() : '';
            return text.isNotEmpty && text.contains(needle);
          });
          if (alive) {
            present.add(p.key);
          } else {
            absent.add(p.key);
          }
        } catch (e) {
          debugPrint('verifyUploads search "$needle" failed: $e');
        }
      }
    }

    debugPrint('verifyUploads: ${probes.length} probed, '
        '${present.length} present, ${absent.length} deleted');
    return TelegramUploadVerdict(present: present, absent: absent);
  }

  /// Deletes messages from Saved Messages — which is Telegram itself, not
  /// just our copy of the list.
  ///
  /// Returns how many ids were sent; [deleteMessages] answers with an
  /// `affectedMessages` count that does not tell us which of our ids landed,
  /// so a successful RPC is taken as "these are gone". The fetch cache is
  /// trimmed and the sync generation bumped so the queue page re-verifies its
  /// badges against Telegram instead of trusting a list we already know is
  /// stale.
  Future<int> deleteMessages(List<int> ids) async {
    final targets = _uniqueInts(ids);
    if (targets.isEmpty) return 0;
    await ensureConnected();
    final res = await _client!.messages
        .deleteMessages(revoke: false, id: targets)
        .timeout(const Duration(seconds: 30));
    if (res.error != null) {
      throw Exception(
          'Telegram ${res.error!.errorCode}: ${res.error!.errorMessage}');
    }
    _lastFetchedMessages.removeWhere((m) => targets.contains(m.id));
    // The grid's own copy has to go in the same pass: the next batch
    // rebuilds its list from this map, and a message the server no longer
    // has must not reappear on the next scroll. `_pagedSeen` deliberately
    // keeps the ids, so a page that was already in flight when the delete
    // happened cannot put them back either.
    _pagedById.removeWhere((id, _) => targets.contains(id));
    _syncGeneration++;
    notifyListeners();
    debugPrint('[TG] deleted ${targets.length} messages');
    return targets.length;
  }

  static List<int> _uniqueInts(List<int> values) {
    final seen = <int>{};
    return [for (final v in values) if (seen.add(v)) v];
  }

  /// Rewrites the caption of an already-sent Saved Messages entry.
  ///
  /// `media` is deliberately left null: Telegram then treats this as a text
  /// edit and keeps the photo/video/document exactly as it was, which is what
  /// a UUID back-fill needs — only the caption changes, and the message keeps
  /// its id, date and file.
  ///
  /// Returns true when Telegram confirmed the edit.
  Future<bool> editMessageCaption(int messageId, String newCaption) async {
    if (messageId <= 0) return false;
    await ensureConnected();
    final res = await _client!.messages
        .editMessage(
          noWebpage: false,
          invertMedia: false,
          peer: const t.InputPeerSelf(),
          id: messageId,
          message: newCaption,
        )
        .timeout(const Duration(seconds: 30));
    if (res.error != null) {
      throw Exception(
          'Telegram ${res.error!.errorCode}: ${res.error!.errorMessage}');
    }
    // Refresh whatever the page is showing so the new caption is not
    // overwritten by a stale cache on the next scroll.
    for (var i = 0; i < _lastFetchedMessages.length; i++) {
      if (_lastFetchedMessages[i].id == messageId) {
        _lastFetchedMessages[i] = _copyCaption(_lastFetchedMessages[i], newCaption);
        break;
      }
    }
    // Same for the paged grid: it rebuilds its list from this map, so a
    // caption edit that only landed here would be undone by the next batch.
    final paged = _pagedById[messageId];
    if (paged != null) {
      _pagedById[messageId] = _copyCaption(paged, newCaption);
    }
    _syncGeneration++;
    notifyListeners();
    return true;
  }

  SavedMessageItem _copyCaption(SavedMessageItem src, String caption) =>
      SavedMessageItem(
        id: src.id,
        date: src.date,
        caption: caption,
        mediaType: src.mediaType,
        fileSize: src.fileSize,
        mimeType: src.mimeType,
        fileName: src.fileName,
        hasLocalCopy: src.hasLocalCopy,
      )
        ..thumbnailId = src.thumbnailId
        ..thumbnailAccessHash = src.thumbnailAccessHash
        ..thumbnailFileReference = src.thumbnailFileReference
        ..thumbSize = src.thumbSize
        ..thumbSizes = src.thumbSizes
        ..dcId = src.dcId
        ..fullSizeType = src.fullSizeType;

  bool _captionMatchesFetched(String title) {
    final needle = MediaIndex.stripTag(title);
    if (needle.isEmpty) return true;
    for (final m in _lastFetchedMessages) {
      // Captions now end in a `[a1b2c3d4]` tag, so compare stripped forms —
      // otherwise every tagged upload would look deleted.
      final caption = MediaIndex.stripTag(m.caption ?? '');
      if (caption.isEmpty) continue;
      if (caption == needle) return true;
      final tag = MediaIndex.parseTag(m.caption);
      if (tag != null && MediaIndex.parseTag(title) == tag) return true;
    }
    return false;
  }

  static List<String> _unique(List<String> values) {
    final seen = <String>{};
    return [for (final v in values) if (seen.add(v)) v];
  }

  List<SavedMessageItem> _parseMessages(List<t.MessageBase> messages) {
    final items = <SavedMessageItem>[];
    for (final msgBase in messages) {
      if (msgBase is t.Message) {
        final mediaType = _detectMediaType(msgBase.media);
        if (mediaType != SavedMediaType.none) {
          final item = SavedMessageItem(
            id: msgBase.id,
            date: msgBase.date,
            caption: msgBase.message,
            mediaType: mediaType,
          );
          if (msgBase.media is t.MessageMediaPhoto) {
            item.mimeType = 'image/jpeg';
            final photo = (msgBase.media as t.MessageMediaPhoto).photo;
            if (photo is t.Photo) {
              item.thumbnailId = photo.id;
              item.thumbnailAccessHash = photo.accessHash;
              item.thumbnailFileReference = photo.fileReference;
              // Largest available rendition — what the full-screen viewer
              // streams. `thumbSizes` (below) keeps every rendition from
              // smallest upward so the grid stays cheap but can still fall
              // back when one size is refused.
              String? fullType;
              int fullBytes = 0;
              final candidates = <MapEntry<String, int>>[];
              for (final s in photo.sizes) {
                int total = 0;
                String? type;
                if (s is t.PhotoSize) {
                  total = s.size;
                  type = s.type;
                } else if (s is t.PhotoSizeProgressive) {
                  total = s.sizes.isNotEmpty ? s.sizes.last : 0;
                  type = s.type;
                }
                if (total <= 0 || type == null || type.isEmpty) continue;
                candidates.add(MapEntry(type, total));
                if (total > fullBytes) {
                  fullBytes = total;
                  fullType = type;
                }
              }
              if (fullType != null && fullBytes > 0) {
                item.fullSizeType = fullType;
                item.fileSize = fullBytes;
              }
              candidates.sort((a, b) => a.value.compareTo(b.value));
              item.thumbSizes =
                  _unique([for (final e in candidates) e.key]);
              item.thumbSize = item.thumbSizes.isNotEmpty
                  ? item.thumbSizes.first
                  : 's';
              if (item.thumbSizes.isEmpty) item.thumbSizes = ['s', 'm'];
            } else {
              debugPrint('Photo not Photo type: ${photo.runtimeType}');
            }
          } else if (msgBase.media is t.MessageMediaDocument) {
            final doc = (msgBase.media as t.MessageMediaDocument).document;
            if (doc is t.Document) {
              item.thumbnailId = doc.id;
              item.thumbnailAccessHash = doc.accessHash;
              item.thumbnailFileReference = doc.fileReference;
              item.fileSize = doc.size;
              item.mimeType = doc.mimeType;
              item.dcId = doc.dcId;

              // The original filename. Written on every upload we make, but
              // it was never read back — without it a document's caption is
              // just a date string and there is nothing to match on.
              for (final attr in doc.attributes) {
                if (attr is t.DocumentAttributeFilename) {
                  final name = attr.fileName;
                  if (name.isNotEmpty) item.fileName = name;
                  break;
                }
              }

              // Telegram stores frame captures in `videoThumbs` (types like
              // "i"/"j") and extension thumbnails in `thumbs` (types like
              // "s"/"m"). A video almost always only has the former, so
              // asking for "s" on a video came back as an RPC error and the
              // tile fell back to an icon — probe the matching family first.
              final frameSizes = <String>[];
              for (final vt in doc.videoThumbs ?? const <t.VideoSizeBase>[]) {
                if (vt is t.VideoSize && vt.type.isNotEmpty) {
                  frameSizes.add(vt.type);
                }
              }
              final extCandidates = <MapEntry<String, int>>[];
              for (final th in doc.thumbs ?? const <t.PhotoSizeBase>[]) {
                int total = 0;
                String? type;
                if (th is t.PhotoSize) {
                  total = th.size;
                  type = th.type;
                } else if (th is t.PhotoSizeProgressive) {
                  total = th.sizes.isNotEmpty ? th.sizes.last : 0;
                  type = th.type;
                }
                if (total <= 0 || type == null || type.isEmpty) continue;
                extCandidates.add(MapEntry(type, total));
              }
              extCandidates.sort((a, b) => a.value.compareTo(b.value));

              final isVideo = mediaType == SavedMediaType.video;
              final ordered = isVideo
                  ? [...frameSizes, ...extCandidates.map((e) => e.key)]
                  : [...extCandidates.map((e) => e.key), ...frameSizes];
              item.thumbSizes = _unique(ordered);
              if (item.thumbSizes.isEmpty) {
                item.thumbSizes = isVideo ? ['i', 's'] : ['s', 'i'];
              }
              item.thumbSize = item.thumbSizes.first;
            }
          }
          items.add(item);
        }
      }
    }
    return items;
  }

  SavedMediaType _detectMediaType(t.MessageMediaBase? media) {
    if (media == null) return SavedMediaType.none;
    if (media is t.MessageMediaPhoto) {
      return SavedMediaType.photo;
    } else if (media is t.MessageMediaDocument) {
      final doc = media.document;
      if (doc is t.Document) {
        var sticker = false;
        var animated = false;
        for (final attr in doc.attributes) {
          if (attr is t.DocumentAttributeVideo) return SavedMediaType.video;
          if (attr is t.DocumentAttributeSticker) sticker = true;
          if (attr is t.DocumentAttributeAnimated) animated = true;
        }
        if (doc.mimeType.startsWith('video/')) return SavedMediaType.video;
        // A photo sent "as file" — or forwarded from an app that attaches
        // pictures that way — reaches Telegram as a document with an image
        // MIME type, never as MessageMediaPhoto. It is still a picture, and
        // classifying it as a plain document is what pushed real photos into
        // the Files tab. The file's extension plays no part in any of this;
        // the message's media kind does. Stickers and GIFs are images too,
        // but they are not photos — they keep their place in Files.
        if (doc.mimeType.startsWith('image/') && !sticker && !animated) {
          return SavedMediaType.photo;
        }
        if (doc.mimeType.startsWith('audio/')) return SavedMediaType.audio;
        return SavedMediaType.document;
      }
      return SavedMediaType.document;
    }
    return SavedMediaType.none;
  }

  Future<void> disconnect() async {
    _streamSub?.cancel();
    _streamSub = null;
    _client = null;
    _connected = false;
    if (_ioSocket != null) {
      try { await _ioSocket!.close(); } catch (_) {}
      _ioSocket = null;
    }
    // Pooled upload connections carry the same auth key on sockets this
    // teardown just invalidated; the next upload opens fresh ones.
    unawaited(_dropIdleLinks());
    notifyListeners();
  }

  HttpServer? _streamServer;
  int _streamPort = 0;

  Future<int> ensureStreamServer() async {
    if (_streamServer != null) return _streamPort;
    _streamServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _streamPort = _streamServer!.port;
    debugPrint('[Stream] started on 127.0.0.1:$_streamPort');
    _streamServer!.listen(_handleRequest);
    return _streamPort;
  }

  void closeStreamServer() {
    _streamServer?.close();
    _streamServer = null;
    debugPrint('[Stream] closed');
  }

  String? streamUrlFor(SavedMessageItem item) {
    if (_streamServer == null) return null;
    return 'http://127.0.0.1:$_streamPort/stream?id=${item.id}';
  }

  void _handleRequest(HttpRequest req) {
    _serveStream(req);
  }

  static const _chunkSize = 512 * 1024;

  Future<void> _serveStream(HttpRequest req) async {
    final idStr = req.uri.queryParameters['id'];
    if (idStr == null) {
      req.response.statusCode = 400;
      await req.response.close();
      return;
    }
    final id = int.tryParse(idStr);
    if (id == null) {
      req.response.statusCode = 400;
      await req.response.close();
      return;
    }

    final item = _findItemById(id);
    if (item == null) {
      req.response.statusCode = 404;
      await req.response.close();
      return;
    }
    if (item.thumbnailId == null || item.thumbnailAccessHash == null || item.thumbnailFileReference == null) {
      req.response.statusCode = 500;
      await req.response.close();
      return;
    }

    final total = item.fileSize ?? 0;
    if (total <= 0) {
      debugPrint('[Stream] id=$id has no known size (fileSize=${item.fileSize}) — refusing to range-serve');
      req.response.statusCode = 500;
      await req.response.close();
      return;
    }

    debugPrint('[Stream] ${req.method} id=$id total=$total');

    // Mutable: a FILE_REFERENCE_EXPIRED below re-reads the message and swaps
    // in the refreshed reference, so the location has to be rebuildable.
    t.InputFileLocationBase buildLocation(SavedMessageItem it) =>
        _fileLocation(it);

    var location = buildLocation(item);

    // AVFoundation always probes with "Range: bytes=0-1" and requires a 206
    // whose Content-Range/Content-Length match the requested window exactly.
    int start = 0;
    int end = total - 1;
    bool partial = false;
    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    if (rangeHeader != null) {
      final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(rangeHeader.trim());
      if (match == null) {
        req.response.statusCode = 416;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        await req.response.close();
        return;
      }
      final rawStart = match.group(1) ?? '';
      final rawEnd = match.group(2) ?? '';
      if (rawStart.isEmpty && rawEnd.isEmpty) {
        req.response.statusCode = 416;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        await req.response.close();
        return;
      }
      if (rawStart.isEmpty) {
        final suffix = int.tryParse(rawEnd) ?? 0;
        start = suffix <= 0 ? total - 1 : total - suffix;
        if (start < 0) start = 0;
        end = total - 1;
      } else {
        start = int.tryParse(rawStart) ?? 0;
        end = rawEnd.isEmpty ? total - 1 : (int.tryParse(rawEnd) ?? total - 1);
      }
      if (start >= total || start > end) {
        req.response.statusCode = 416;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        await req.response.close();
        return;
      }
      if (end > total - 1) end = total - 1;
      partial = true;
    }
    final length = end - start + 1;

    // AVFoundation is pickier than a browser: an octet-stream/mp4 label that
    // contradicts the container makes it bail out with a CoreMedia error.
    String contentType;
    final mime = item.mimeType;
    if (item.mediaType == SavedMediaType.photo) {
      contentType = 'image/jpeg';
    } else if (mime != null && (mime.startsWith('video/') || mime.startsWith('audio/'))) {
      contentType = mime;
    } else if (item.mediaType == SavedMediaType.video) {
      contentType = 'video/mp4';
    } else {
      contentType = 'application/octet-stream';
    }

    void setHeaders() {
      req.response.statusCode = partial ? 206 : 200;
      req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      req.response.headers.set(HttpHeaders.contentTypeHeader, contentType);
      req.response.headers.contentLength = length;
      if (partial) {
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
      }
    }

    if (req.method == 'HEAD') {
      setHeaders();
      await req.response.close();
      debugPrint('[Stream] HEAD id=$id length=$length');
      return;
    }

    if (_client == null) {
      try {
        await ensureConnected();
      } catch (e) {
        debugPrint('[Stream] reconnect failed: $e');
      }
    }
    if (_client == null) {
      req.response.statusCode = 503;
      await req.response.close();
      return;
    }

    // getFile only accepts 4096-aligned offsets, so every fetch starts at
    // alignDown(pos) and the leading bytes before `pos` are dropped.
    // `pos` is the first byte still owed to the client.
    int pos = start;
    int sent = 0;

    // One dropped chunk used to truncate a response whose Content-Length was
    // already committed — AVFoundation then reports a CoreMedia/NSURLError
    // failure for a file that is perfectly fine. Retry hard instead.
    Future<Uint8List?> fetchChunk(int offset) async {
      var precise = true;
      for (var attempt = 0; attempt < 3; attempt++) {
        if (_client == null) {
          try {
            await ensureConnected();
          } catch (e) {
            debugPrint('[Stream] reconnect failed: $e');
          }
        }
        final client = _client;
        if (client == null) return null;
        try {
          final result = await client.upload.getFile(
            precise: precise,
            cdnSupported: false,
            location: location,
            offset: offset,
            limit: _chunkSize,
          ).timeout(const Duration(seconds: 30));
          final err = result.error;
          if (err != null) {
            debugPrint('[Stream] getFile offset=$offset attempt=$attempt '
                'precise=$precise: $err');
            final msg = err.errorMessage;
            if (msg.contains('FILE_REFERENCE') && attempt < 2) {
              if (await _refreshMessageReference(id)) {
                location = buildLocation(item);
                continue;
              }
            }
            precise = false;
            continue;
          }
          if (result.result is! t.UploadFile) {
            debugPrint('[Stream] unexpected type at offset=$offset: '
                '${result.result.runtimeType}');
            precise = false;
            continue;
          }
          final bytes = (result.result as t.UploadFile).bytes;
          if (bytes.isEmpty) return null;
          return bytes;
        } catch (e) {
          debugPrint('[Stream] getFile offset=$offset attempt=$attempt error: $e');
          final s = e.toString();
          if (s.contains('SocketException') ||
              s.contains('TimeoutException') ||
              s.contains('Closed')) {
            try {
              await ensureConnected(force: true);
            } catch (_) {}
          }
          precise = false;
        }
      }
      return null;
    }

    Uint8List? buf;
    int bufPos = 0;

    try {
      final firstAligned = (pos ~/ 4096) * 4096;
      final first = await fetchChunk(firstAligned);
      if (first == null || first.isEmpty) {
        req.response.statusCode = 502;
        await req.response.close();
        return;
      }
      buf = first;
      bufPos = pos - firstAligned;
      if (bufPos >= buf.length) {
        req.response.statusCode = 502;
        await req.response.close();
        return;
      }

      // Headers are committed only after the first chunk is in hand, so a
      // Telegram failure becomes an honest 502 instead of a truncated 200 that
      // AVPlayer reports as "the server is not correctly configured".
      setHeaders();

      while (sent < length) {
        if (buf == null) {
          final aligned = (pos ~/ 4096) * 4096;
          final chunk = await fetchChunk(aligned);
          if (chunk == null || chunk.isEmpty) break;
          buf = chunk;
          bufPos = pos - aligned;
          // The server handed back less than the alignment gap: nothing here
          // covers `pos`, so continuing would loop forever.
          if (bufPos < 0 || bufPos >= buf.length) break;
        }

        final available = buf.length - bufPos;
        var take = available;
        if (sent + take > length) take = length - sent;

        req.response.add(buf.sublist(bufPos, bufPos + take));
        bufPos += take;
        sent += take;
        pos += take;
        if (sent >= length) break;

        // Back-pressure: without it the whole requested range is pulled out
        // of Telegram into memory as fast as the network allows, no matter
        // how little of it AVPlayer has asked for so far.
        try {
          await req.response.flush();
        } catch (e) {
          debugPrint('[Stream] flush aborted: $e');
          return;
        }

        if (bufPos >= buf.length) buf = null;
      }
    } catch (e) {
      debugPrint('[Stream] error: $e');
    }

    debugPrint('[Stream] served id=$id bytes=$sent/$length');
    try {
      await req.response.close();
    } catch (e) {
      debugPrint('[Stream] close failed: $e');
    }
  }

  /// Re-reads a single message so an expired file reference can be replaced.
  /// Returns true when the cached item was refreshed.
  Future<bool> _refreshMessageReference(int id) async {
    try {
      await ensureConnected();
      final res = await _client!.messages
          .getMessages(id: [t.InputMessageID(id: id)])
          .timeout(const Duration(seconds: 20));
      if (res.error != null) {
        debugPrint('[Stream] refresh ref id=$id: ${res.error}');
        return false;
      }
      SavedMessageItem? fresh;
      for (final it in _parseMessages(_rawMessages(res.result))) {
        if (it.id == id) {
          fresh = it;
          break;
        }
      }
      final existing = _findItemById(id);
      if (fresh == null || existing == null) return false;
      if (fresh.thumbnailFileReference == null) return false;
      existing.thumbnailId = fresh.thumbnailId;
      existing.thumbnailAccessHash = fresh.thumbnailAccessHash;
      existing.thumbnailFileReference = fresh.thumbnailFileReference;
      existing.thumbSize = fresh.thumbSize;
      existing.thumbSizes = fresh.thumbSizes;
      existing.dcId = fresh.dcId;
      existing.fullSizeType = fresh.fullSizeType;
      existing.fileSize = fresh.fileSize;
      existing.mimeType = fresh.mimeType;
      debugPrint('[Stream] refreshed file reference for id=$id');
      return true;
    } catch (e) {
      debugPrint('[Stream] refresh ref id=$id failed: $e');
      return false;
    }
  }

  SavedMessageItem? _findItemById(int id) {
    for (final item in _lastFetchedMessages) {
      if (item.id == id) return item;
    }
    return null;
  }

  /// Writable folder for downloads.
  ///
  /// `Directory.systemTemp` is the app container's `tmp` on iOS but
  /// `/data/local/tmp` on Android, where an ordinary app has no write access
  /// — the `create()` there threw before the `try` and took the whole
  /// download with it. The documents directory is writable on every platform
  /// and outlives the app, which is what the share sheet needs.
  Future<Directory> _downloadDir() async {
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (e) {
      debugPrint('[Download] path_provider unavailable: $e — using temp dir');
      base = Directory.systemTemp;
    }
    final dir = Directory('${base.path}/Telegram Downloads');
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  /// Where [item]'s bytes live. Photos are not documents: handing a photo id
  /// to `InputDocumentFileLocation` is rejected outright, which is how a
  /// photo used to "download" into a 0-byte file that the UI then reported
  /// as a success.
  t.InputFileLocationBase _fileLocation(SavedMessageItem it) {
    if (it.mediaType == SavedMediaType.photo) {
      return t.InputPhotoFileLocation(
        id: it.thumbnailId!,
        accessHash: it.thumbnailAccessHash!,
        fileReference: it.thumbnailFileReference!,
        thumbSize: it.fullSizeType ?? it.thumbSize ?? '',
      );
    }
    return t.InputDocumentFileLocation(
      id: it.thumbnailId!,
      accessHash: it.thumbnailAccessHash!,
      fileReference: it.thumbnailFileReference!,
      thumbSize: '',
    );
  }

  static const Map<String, String> _mimeExtensions = {
    'video/mp4': 'mp4',
    'video/quicktime': 'mov',
    'video/x-matroska': 'mkv',
    'video/webm': 'webm',
    'video/x-msvideo': 'avi',
    'image/jpeg': 'jpg',
    'image/png': 'png',
    'image/gif': 'gif',
    'image/webp': 'webp',
    'audio/mp4': 'm4a',
    'audio/mpeg': 'mp3',
    'audio/ogg': 'ogg',
    'application/pdf': 'pdf',
    'application/zip': 'zip',
    'application/json': 'json',
    'text/plain': 'txt',
    'application/msword': 'doc',
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document':
        'docx',
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet': 'xlsx',
  };

  static String _extensionFor(SavedMessageItem item) {
    final mime = (item.mimeType ?? '').toLowerCase();
    final known = _mimeExtensions[mime];
    if (known != null) return known;
    if (mime.contains('/')) {
      final sub = mime.split('/').last;
      if (RegExp(r'^[a-z0-9]{1,8}$').hasMatch(sub)) return sub;
    }
    switch (item.mediaType) {
      case SavedMediaType.photo:
        return 'jpg';
      case SavedMediaType.video:
        return 'mp4';
      case SavedMediaType.audio:
        return 'm4a';
      case SavedMediaType.document:
        return 'bin';
      case SavedMediaType.none:
        return 'bin';
    }
  }

  /// The document's own name when it has one — otherwise an id-based name —
  /// made unique inside [dir] so re-downloading doesn't overwrite a previous
  /// copy (or, worse, be silently reported as done for a file that was never
  /// written).
  static String _downloadFileName(SavedMessageItem item, Directory dir) {
    var stem = (item.fileName ?? '')
        .replaceAll(RegExp(r'[/\\:*?"<>|]'), '_')
        .trim();
    var ext = '';
    if (stem.isEmpty) {
      stem = 'telegram_${item.id}';
      ext = '.${_extensionFor(item)}';
    } else {
      final dot = stem.lastIndexOf('.');
      if (dot > 0 && dot < stem.length - 1) {
        ext = stem.substring(dot);
        stem = stem.substring(0, dot);
      } else {
        ext = '.${_extensionFor(item)}';
      }
    }
    if (stem.isEmpty) stem = 'telegram_${item.id}';

    var candidate = '$stem$ext';
    var n = 1;
    while (File('${dir.path}/$candidate').existsSync() && n < 100) {
      candidate = '$stem($n)$ext';
      n++;
    }
    return candidate;
  }

  /// Downloads the full-size bytes of [item] and returns the file path.
  ///
  /// Never throws: every failure comes back as `null` with the reason handed
  /// to [onError], so the caller can tell the user what went wrong instead of
  /// watching a button do nothing.
  Future<String?> downloadVideoFile(
    SavedMessageItem item, {
    void Function(double)? onProgress,
    void Function(String)? onStatus,
    void Function(String)? onError,
  }) async {
    String? fail(String reason) {
      debugPrint('[Download] id=${item.id} failed: $reason');
      onError?.call(reason);
      return null;
    }

    if (item.thumbnailId == null ||
        item.thumbnailAccessHash == null ||
        item.thumbnailFileReference == null) {
      return fail('This item has no downloadable file');
    }

    Directory dir;
    try {
      dir = await _downloadDir();
    } catch (e) {
      return fail('Cannot create a download folder: $e');
    }

    final file = File('${dir.path}/${_downloadFileName(item, dir)}');
    var location = _fileLocation(item);
    var refRefreshed = false;
    final total = item.fileSize;
    const chunkSize = 512 * 1024;

    RandomAccessFile? raf;
    Future<void> closeRaf() async {
      final f = raf;
      raf = null;
      if (f == null) return;
      try {
        await f.close();
      } catch (_) {}
    }

    Future<String?> bail(String reason) async {
      await closeRaf();
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
      return fail(reason);
    }

    try {
      raf = await file.open(mode: FileMode.write);
      onStatus?.call('Starting download…');

      int offset = 0; // first byte still owed
      int written = 0;
      var shortReads = 0;

      while (true) {
        // `getFile` only takes offsets divisible by 4096, so requests are
        // always made at an aligned offset and the bytes before `offset` are
        // dropped from the response.
        final aligned = (offset ~/ 4096) * 4096;
        Uint8List? chunk;
        String? lastError;

        for (var attempt = 0; attempt < 4 && chunk == null; attempt++) {
          if (_client == null) {
            try {
              await ensureConnected();
            } catch (e) {
              lastError = 'Not connected to Telegram ($e)';
              continue;
            }
          }
          try {
            final result = await _client!.upload
                .getFile(
                  precise: false,
                  cdnSupported: false,
                  location: location,
                  offset: aligned,
                  limit: chunkSize,
                )
                .timeout(const Duration(seconds: 30));

            final err = result.error;
            if (err != null) {
              final msg = err.errorMessage;
              lastError = msg;
              debugPrint('[Download] id=${item.id} offset=$aligned '
                  'attempt=$attempt: $msg');
              if (msg.contains('FILE_REFERENCE') && !refRefreshed) {
                // Telegram drops file references after a while; re-reading
                // the message swaps in a fresh one.
                refRefreshed = true;
                if (await _refreshMessageReference(item.id)) {
                  location = _fileLocation(item);
                  continue;
                }
              }
              if (msg.startsWith('FILE_MIGRATE')) {
                lastError = 'the file lives on another Telegram data '
                    'center ($msg), which this session is not connected to';
                break;
              }
              if (msg.contains('LOCATION_INVALID') || msg.contains('OFFSET')) {
                break;
              }
              continue;
            }
            if (result.result is! t.UploadFile) {
              lastError = 'Telegram sent an unexpected response';
              continue;
            }
            final bytes = (result.result as t.UploadFile).bytes;
            if (bytes.isEmpty) break;
            chunk = bytes;
          } catch (e) {
            lastError = '$e';
            debugPrint(
                '[Download] id=${item.id} offset=$aligned threw: $e');
            final s = e.toString();
            if (s.contains('SocketException') ||
                s.contains('Timeout') ||
                s.contains('Closed')) {
              try {
                await ensureConnected(force: true);
              } catch (_) {}
            }
          }
        }

        if (chunk == null) {
          return bail('Download failed: ${lastError ?? 'Telegram returned no data'}');
        }

        final skip = offset - aligned;
        if (skip >= chunk.length) {
          return bail('Telegram sent a chunk that does not cover the file offset');
        }
        await raf!.writeFrom(chunk, skip, chunk.length);
        final delta = chunk.length - skip;
        offset += delta;
        written += delta;

        if (total != null && total > 0) {
          onProgress?.call((written / total).clamp(0.0, 1.0));
          onStatus?.call(
              'Downloaded ${(written / 1024 / 1024).toStringAsFixed(1)} MB of '
              '${(total / 1000 / 1000).toStringAsFixed(1)} MB');
        } else {
          onStatus
              ?.call('Downloaded ${(written / 1024 / 1024).toStringAsFixed(1)} MB');
        }

        if (chunk.length >= chunkSize) {
          shortReads = 0;
          continue;
        }
        // A short read means the server is out of bytes. Trust it only when
        // there is no announced size to contradict it — otherwise ask again
        // rather than handing back a truncated file.
        if (total == null || total <= 0 || written >= total) break;
        if (++shortReads > 3) {
          return bail('Only ${(written / 1024 / 1024).toStringAsFixed(1)} MB of '
              '${(total / 1024 / 1024).toStringAsFixed(1)} MB arrived — try again');
        }
      }

      await closeRaf();
      onStatus?.call('Download complete');
      onProgress?.call(1.0);
      return file.path;
    } catch (e) {
      debugPrint('[Download] id=${item.id} error: $e');
      await closeRaf();
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
      return fail('Download failed: $e');
    } finally {
      await closeRaf();
    }
  }

  /// One in-flight request per file id. The grid builds a `FutureBuilder`
  /// for every tile on every rebuild, so without this a single tap on the
  /// screen re-fired dozens of `getFile` RPCs down the one MTProto socket
  /// and starved them all past their timeouts.
  final Map<int, Future<Uint8List?>> _thumbnailRequests = {};

  /// Ids whose fetch came back empty, so a refresh can retry them.
  final Set<int> _failedThumbnails = {};
  final _Semaphore _thumbSlots = _Semaphore(6);

  void clearThumbnailCache() {
    _thumbnailCache.clear();
    _thumbnailRequests.clear();
    _failedThumbnails.clear();
  }

  /// Drops only the requests that returned nothing. A cached failure would
  /// otherwise be served to every later rebuild and the tile would stay an
  /// icon until the app restarted.
  void clearFailedThumbnails() {
    for (final key in _failedThumbnails) {
      _thumbnailRequests.remove(key);
    }
    _failedThumbnails.clear();
  }

  Future<Uint8List?> getThumbnail(SavedMessageItem item) {
    final key = item.thumbnailId;
    if (key == null) return Future<Uint8List?>.value(null);
    final pending = _thumbnailRequests[key];
    if (pending != null) return pending;

    final future = _fetchThumbnail(item, key);
    _thumbnailRequests[key] = future;
    future.then((bytes) {
      if (bytes != null) return;
      _failedThumbnails.add(key);
      // Don't pin a broken tile forever, but don't hammer the socket either.
      Future.delayed(const Duration(seconds: 5), () {
        if (identical(_thumbnailRequests[key], future)) {
          _thumbnailRequests.remove(key);
          _failedThumbnails.remove(key);
        }
      });
    }, onError: (_) {
      // Never leave a rejected future in the map: every later request would
      // be handed the same rejection and the tile could never recover.
      _thumbnailRequests.remove(key);
      _failedThumbnails.remove(key);
    });
    return future;
  }

  Future<Uint8List?> _fetchThumbnail(SavedMessageItem item, int cacheKey) async {
    await _thumbSlots.acquire();
    try {
      final cached = _thumbnailCache[cacheKey];
      if (cached != null) return cached;

      if (_client == null) {
        debugPrint('[getThumb] client null, reconnecting…');
        try {
          await ensureConnected();
        } catch (e) {
          debugPrint('[getThumb] reconnect failed: $e');
        }
      }
      if (item.thumbnailId == null || _client == null) {
        debugPrint('[getThumb] skip client=${_client != null} thumbId=${item.thumbnailId}');
        return null;
      }

      final sizes = item.thumbSizes.isNotEmpty
          ? item.thumbSizes
          : <String>[item.thumbSize ?? 's'];
      var refRefreshed = false;

      for (final size in sizes) {
        final bytes = await _fetchThumbAtSize(item, size, refreshRef: () async {
          if (refRefreshed) return false;
          refRefreshed = true;
          return _refreshMessageReference(item.id);
        });
        if (bytes != null) {
          _thumbnailCache[cacheKey] = bytes;
          return bytes;
        }
      }
      debugPrint('[getThumb] giving up id=${item.id} type=${item.mediaType} '
          'dc=${item.dcId} sizes=$sizes');
      return null;
    } finally {
      _thumbSlots.release();
    }
  }

  /// One rendition, a few passes. The second pass flips `precise`, which is
  /// the mode `downloadVideoFile` uses successfully, and a thrown error
  /// forces the socket back up before the last try.
  Future<Uint8List?> _fetchThumbAtSize(
    SavedMessageItem item,
    String size, {
    required Future<bool> Function() refreshRef,
  }) async {
    var refRefreshed = false;
    for (int attempt = 0; attempt < 3; attempt++) {
      try {
        // Built per pass: a FILE_REFERENCE refresh below rewrites the fields
        // on `item` in place, so the location has to be rebuilt to pick it up.
        final location = _buildThumbnailLocation(item, size);
        if (location == null) return null;

        final result = await _client!.upload.getFile(
          precise: attempt == 1,
          cdnSupported: false,
          location: location,
          offset: 0,
          // Progressive renditions can be larger than 128 KB, and a
          // truncated JPEG fails to decode — the tile then shows nothing.
          limit: 512 * 1024,
        ).timeout(const Duration(seconds: 15));

        if (result.error != null) {
          final err = '${result.error}';
          debugPrint('[getThumb] id=${item.id} size=$size attempt=$attempt err=$err');
          if (err.contains('FILE_REFERENCE') && !refRefreshed) {
            refRefreshed = true;
            if (await refreshRef()) {
              attempt--;
              continue;
            }
          }
          // This rendition is unusable; let the caller try the next size
          // rather than burning the remaining passes on the same one.
          return null;
        }

        if (result.result is t.UploadFile) {
          final bytes = (result.result as t.UploadFile).bytes;
          if (bytes.isEmpty) return null;
          debugPrint('[getThumb] id=${item.id} size=$size bytes=${bytes.length}');
          return bytes;
        }
        return null;
      } catch (e) {
        debugPrint('[getThumb] id=${item.id} size=$size attempt=$attempt threw $e');
        if (attempt < 2 && !_isNonRetryable(e)) {
          // Only tear the socket down when it actually looks dead — a
          // forced reconnect would also kill a video that is streaming.
          try {
            await ensureConnected(force: true);
          } catch (_) {}
          continue;
        }
        return null;
      }
    }
    return null;
  }

  t.InputFileLocationBase? _buildThumbnailLocation(
      SavedMessageItem item, String size) {
    if (item.thumbnailId == null ||
        item.thumbnailAccessHash == null ||
        item.thumbnailFileReference == null) {
      debugPrint('_buildThumbnailLocation: missing fields id=${item.thumbnailId} hash=${item.thumbnailAccessHash} ref=${item.thumbnailFileReference != null} size=$size type=${item.mediaType}');
      return null;
    }
    if (item.mediaType == SavedMediaType.photo) {
      return t.InputPhotoFileLocation(
        id: item.thumbnailId!,
        accessHash: item.thumbnailAccessHash!,
        fileReference: item.thumbnailFileReference!,
        thumbSize: size,
      );
    }
    return t.InputDocumentFileLocation(
      id: item.thumbnailId!,
      accessHash: item.thumbnailAccessHash!,
      fileReference: item.thumbnailFileReference!,
      thumbSize: size,
    );
  }

  static Future<void> setDefaultDestination(UploadDestination dest) async {
    await _storage.write(key: _defaultDestKey, value: dest.name);
  }

  static Future<UploadDestination> getDefaultDestination() async {
    final val = await _storage.read(key: _defaultDestKey);
    if (val == null) return UploadDestination.youtube;
    return UploadDestination.values.firstWhere(
      (e) => e.name == val,
      orElse: () => UploadDestination.youtube,
    );
  }
}

/// The three media tabs on the Telegram page. The service needs to know
/// which one is asking for a batch so it advances only the filters that
/// tab reads from, and which counts make up its total.
enum TelegramTab { videos, photos, files }

/// One `messages.search` filter the scroll-batched grid pages through.
enum _PagedSource { photos, documents, music, voice, gifs, videos }

extension _PagedSourceFilter on _PagedSource {
  t.MessagesFilterBase get filter => switch (this) {
        _PagedSource.photos => const t.InputMessagesFilterPhotos(),
        _PagedSource.documents => const t.InputMessagesFilterDocument(),
        _PagedSource.music => const t.InputMessagesFilterMusic(),
        _PagedSource.voice => const t.InputMessagesFilterVoice(),
        _PagedSource.gifs => const t.InputMessagesFilterGif(),
        _PagedSource.videos => const t.InputMessagesFilterVideo(),
      };
}

/// Where one media filter's scroll-batched walk has got to.
class _PagedCursor {
  /// Next `messages.search` offset; starts past any real message id so the
  /// first page comes back newest-first.
  int offsetId = 1 << 30;

  /// Messages this filter has handed over across all of its batches.
  int collected = 0;

  /// Set once the server has nothing more (or the cap was reached); a
  /// cursor that never got a page because its first attempt failed stays
  /// un-exhausted so the tab's round-robin walks back into it.
  bool exhausted = false;

  /// Server total for this filter, captured from the first response that
  /// carried a count.
  int? count;
}

/// Result of a single `messages.search` page.
class _SearchPage {
  const _SearchPage(this.items, this.nextOffsetId, this.count);

  /// Parsed messages from this page, newest first.
  final List<SavedMessageItem> items;

  /// Offset to continue from, or null when the filter is exhausted.
  final int? nextOffsetId;

  /// The server's total matching the filter, if the response carried one.
  final int? count;
}

enum SavedMediaType { none, photo, video, document, audio }

class SavedMessageItem {
  final int id;
  final DateTime date;
  final String? caption;
  final SavedMediaType mediaType;
  int? thumbnailId;
  int? thumbnailAccessHash;
  Uint8List? thumbnailFileReference;
  String? thumbSize;

  /// Every rendition Telegram advertised, best first. One guess is not
  /// enough: a size the server never generated comes back as an RPC error,
  /// which is how video tiles ended up permanently without a thumbnail.
  List<String> thumbSizes = const [];

  /// The datacenter that hosts the underlying file. Only used for logging —
  /// a mismatch shows up as FILE_MIGRATE in the thumbnail diagnostics.
  int? dcId;

  String? fullSizeType;
  int? fileSize;
  String? mimeType;
  bool hasLocalCopy;

  /// Original filename, read from the document's `DocumentAttributeFilename`.
  ///
  /// Telegram captions are the date-formatted title, so this is the only
  /// field that still resembles the file on disk — which makes it the strongest
  /// signal for matching a message back to a local asset during UUID back-fill.
  String? fileName;

  SavedMessageItem({
    required this.id,
    required this.date,
    this.caption,
    required this.mediaType,
    this.fileSize,
    this.mimeType,
    this.fileName,
    this.hasLocalCopy = false,
  });

  /// The UUID tag this message already carries, if any.
  String? get shortTag => MediaIndex.parseTag(caption);
}

/// One entry of the upload queue that should be checked against Telegram.
class TelegramUploadProbe {
  const TelegramUploadProbe({required this.key, this.messageId, this.title});

  /// Caller-scoped id (the upload job id).
  final String key;

  /// Telegram message id, when the upload recorded one.
  final int? messageId;

  /// Caption/title used to find legacy uploads that predate message ids.
  final String? title;
}

/// Result of one round of checking uploads against Telegram.
///
/// Only what was actually determined is listed. Anything in neither set was
/// not verifiable this round (no id, failed search) and must keep whatever the
/// caller already believed about it — a failed probe is not proof of anything.
class TelegramUploadVerdict {
  const TelegramUploadVerdict({required this.present, required this.absent});

  /// Confirmed still in Telegram.
  final Set<String> present;

  /// Confirmed deleted from Telegram.
  final Set<String> absent;
}

/// One connection an upload runs on.
///
/// [dedicated] marks a socket opened for this upload alone — its own seqno
/// counter, so nothing a sibling upload sends can be sequenced against it.
/// The service's own connection is wrapped with `dedicated: false`, where
/// [_TelegramService_serialized] is what keeps two files from interleaving.
class _UploadLink {
  _UploadLink._({
    required this.dedicated,
    required tg.Client Function() client,
    required this.reconnect,
    required this.close,
  }) : _clientFn = client;

  /// Whether this link owns a socket of its own.
  final bool dedicated;

  final tg.Client Function() _clientFn;

  /// Read fresh on every use: a reconnect swaps the client underneath, so a
  /// captured reference would be pointing at a socket that is already closed.
  tg.Client get client => _clientFn();

  /// Replaces this link's socket (and only this link's).
  final Future<void> Function() reconnect;

  /// Closes the socket, if this link owns one.
  final Future<void> Function() close;
}

/// Counting semaphore that hands its slot straight to the next waiter so the
/// active count never dips and a burst cannot slip past the limit.
class _Semaphore {
  _Semaphore(this._max);

  final int _max;
  int _active = 0;
  final List<Completer<void>> _waiters = [];

  Future<void> acquire() async {
    if (_active < _max) {
      _active++;
      return;
    }
    final waiter = Completer<void>();
    _waiters.add(waiter);
    await waiter.future;
  }

  void release() {
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete();
      return;
    }
    _active--;
  }
}

final Map<int, Uint8List> _thumbnailCache = {};
