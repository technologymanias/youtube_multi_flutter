import 'dart:convert';

import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_app/services/durable_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, String> vault;

  setUp(() {
    vault = <String, String>{};
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(vault);
    SharedPreferences.setMockInitialValues({});
  });

  String blob(String title, {required String savedAt}) =>
      jsonEncode({'title': title, 'savedAt': savedAt});

  const older = '2024-01-01T00:00:00.000000';
  const newer = '2025-06-01T00:00:00.000000';

  group('DurableStore', () {
    test('the mirror is the twin key of the secure key', () {
      expect(DurableStore.mirrorKeyFor('upload_queue'),
          'upload_queue_mirror');
      expect(DurableStore.mirrorKeyFor('media_index_v1'),
          'media_index_v1_mirror');
    });

    test('stampOf reads the savedAt inside a blob, 0 for anything else', () {
      expect(DurableStore.stampOf(null), 0);
      expect(DurableStore.stampOf(''), 0);
      expect(DurableStore.stampOf('not json at all'), 0);
      expect(DurableStore.stampOf('"a string"'), 0);
      expect(DurableStore.stampOf('{}'), 0);
      expect(DurableStore.stampOf('{"savedAt": "whenever"}'), 0);
      final stamp = DateTime.utc(2025, 6, 1).microsecondsSinceEpoch;
      expect(
          DurableStore.stampOf(jsonEncode({
            'savedAt':
                DateTime.utc(2025, 6, 1).toIso8601String(),
          })),
          stamp);
    });

    test('a read takes the newer of the two copies', () async {
      final store = DurableStore();

      // Mirror ahead — a save the keychain refused to take.
      vault['k'] = blob('secure', savedAt: older);
      SharedPreferences.setMockInitialValues(
          {DurableStore.mirrorKeyFor('k'): blob('mirror', savedAt: newer)});
      var read = await store.read(key: 'k');
      expect(jsonDecode(read.value!)['title'], 'mirror');
      expect(read.unreadable, isFalse);

      // Secure ahead — the mirror is a stale survivor.
      vault['k'] = blob('secure', savedAt: newer);
      SharedPreferences.setMockInitialValues(
          {DurableStore.mirrorKeyFor('k'): blob('mirror', savedAt: older)});
      read = await store.read(key: 'k');
      expect(jsonDecode(read.value!)['title'], 'secure');
      expect(read.unreadable, isFalse);
    });

    test('a stampless copy loses to a stamped one', () async {
      // Everything written before stamps existed reads as "oldest", so a
      // mirrored save always beats an old secure-only blob.
      vault['k'] = jsonEncode({'title': 'legacy'});
      SharedPreferences.setMockInitialValues({
        DurableStore.mirrorKeyFor('k'): blob('mirrored', savedAt: older),
      });
      final read = await DurableStore().read(key: 'k');
      expect(jsonDecode(read.value!)['title'], 'mirrored');
      expect(read.unreadable, isFalse);
    });

    test('a keychain that throws falls back to the mirror', () async {
      FlutterSecureStoragePlatform.instance = _NeverReadStorage(vault);
      SharedPreferences.setMockInitialValues(
          {DurableStore.mirrorKeyFor('k'): blob('mirrored', savedAt: older)});
      final read = await DurableStore().read(key: 'k');
      expect(jsonDecode(read.value!)['title'], 'mirrored');
      expect(read.secureError, isNotNull);
      expect(read.unreadable, isFalse,
          reason: 'the mirror is a successful read, not a failure');
    });

    test('a keychain that throws with no mirror is unreadable', () async {
      FlutterSecureStoragePlatform.instance = _NeverReadStorage(vault);
      final read = await DurableStore().read(key: 'k');
      expect(read.value, isNull);
      expect(read.secureError, isNotNull);
      expect(read.unreadable, isTrue,
          reason: 'this is the one case where every save must be refused');
    });

    test('a keychain that fails once is retried rather than given up on',
        () async {
      final flaky = _FlakyReadStorage(vault, failures: 1);
      FlutterSecureStoragePlatform.instance = flaky;
      vault['k'] = blob('secure', savedAt: newer);

      final read = await DurableStore().read(key: 'k');
      expect(flaky.attempts, 2);
      expect(read.value, isNotNull);
      expect(read.secureError, isNull);
      expect(read.unreadable, isFalse);
    });

    test('a successful write lands in both stores', () async {
      final store = DurableStore();
      final ok = await store.write(key: 'k', value: blob('both', savedAt: newer));
      expect(ok, isTrue);

      final prefs = await SharedPreferences.getInstance();
      expect(vault['k'], blob('both', savedAt: newer));
      expect(prefs.getString(DurableStore.mirrorKeyFor('k')),
          blob('both', savedAt: newer));
    });

    test('a write the keychain refuses still reaches the mirror', () async {
      FlutterSecureStoragePlatform.instance = _NeverWriteStorage(vault);

      final ok = await DurableStore().write(key: 'k', value: blob('kept', savedAt: newer));
      expect(ok, isFalse, reason: 'only the secure copy is reported lost');

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(DurableStore.mirrorKeyFor('k')),
          blob('kept', savedAt: newer),
          reason: 'the mirror write is what makes this save a save');
    });
  });
}

/// A vault whose reads fail a fixed number of times — a keychain that is
/// briefly unavailable and then answers, which is the common case.
class _FlakyReadStorage extends TestFlutterSecureStoragePlatform {
  _FlakyReadStorage(super.data, {required this.failures});

  final int failures;
  int attempts = 0;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    attempts++;
    if (attempts <= failures) throw StateError('keychain locked');
    return data[key];
  }
}

/// A vault whose reads always throw — an unreadable keychain, with nothing
/// on the other side to stand in for it.
class _NeverReadStorage extends TestFlutterSecureStoragePlatform {
  _NeverReadStorage(super.data);

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async =>
      throw StateError('keychain unavailable');
}

/// A vault that refuses every write, like an entitlement change that lets
/// the app read old secrets but not persist new ones.
class _NeverWriteStorage extends TestFlutterSecureStoragePlatform {
  _NeverWriteStorage(super.data);

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async =>
      throw StateError('keychain read-only');
}
