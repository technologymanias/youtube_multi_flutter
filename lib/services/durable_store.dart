import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// What one dual-store read found.
///
/// The queue and the media index have always lived in [FlutterSecureStorage],
/// which is the right place for them — until the keychain refuses to hand the
/// blob back. That happens in the wild (a transient `errSecInteractionNotAllowed`
/// while the device is locked, an entitlement/signing change between builds, a
/// plugin that throws mid-launch), and from the inside it is indistinguishable
/// from "nothing was ever stored": the app then shows an empty queue, empty
/// statistics, and — if it saves — erases the real one for good.
///
/// So every blob is kept in *two* places, and this is what a read of both
/// found.
class DurableRead {
  const DurableRead({this.value, this.secureError, this.mirrorError});

  /// The copy to use: the newer of the two, or whichever one exists.
  /// Null only when neither store produced anything.
  final String? value;

  /// Non-null when the secure-storage read threw.
  final Object? secureError;

  /// Non-null when the SharedPreferences mirror could not be read (it is
  /// optional — a failure here only matters when there is nothing else).
  final Object? mirrorError;

  /// True when storage must be treated as unreadable: the secure copy threw
  /// *and* the mirror had nothing to stand in for it.
  ///
  /// While this holds, no save may run — we do not know what is really
  /// stored, and writing the (empty) in-memory state over it is exactly the
  /// loss this class exists to prevent.
  bool get unreadable => value == null && secureError != null;
}

/// Reads and writes one blob in two independent stores.
///
/// * **Secure** — `FlutterSecureStorage` (keychain / EncryptedSharedPreferences),
///   the historical home of the data.
/// * **Mirror** — `SharedPreferences`, a plain plist/XML file that is not
///   subject to keychain availability, entitlement or accessibility rules.
///
/// Reads take the newer copy (see [stampOf]); writes go to the mirror first —
/// it is the reliable one — and then to secure storage with retries. A secure
/// write that still fails costs a log line, not the data: the mirror holds it
/// and the next read will find it.
class DurableStore {
  DurableStore({
    FlutterSecureStorage? secure,
    this.readAttempts = 2,
    this.writeAttempts = 3,
  }) : _secure = secure ?? const FlutterSecureStorage();

  final FlutterSecureStorage _secure;

  /// How many times a secure-storage read is attempted before giving up.
  /// A keychain read that fails once at launch (device just unlocked, app
  /// started in the background) usually succeeds a moment later.
  final int readAttempts;

  /// How many times a secure-storage write is attempted.
  final int writeAttempts;

  static const _backoffStep = Duration(milliseconds: 150);

  /// The SharedPreferences twin of [key].
  static String mirrorKeyFor(String key) => '${key}_mirror';

  /// The `savedAt` stamp inside a stored blob, or 0 when it carries none —
  /// every blob written before stamps existed reads as "oldest", so a stamped
  /// copy always wins over an unstamped one and vice versa never.
  static int stampOf(String? raw) {
    if (raw == null || raw.isEmpty) return 0;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return 0;
      final stamp = decoded['savedAt'];
      if (stamp is! String) return 0;
      return DateTime.tryParse(stamp)?.microsecondsSinceEpoch ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Reads both copies and returns the newer one.
  Future<DurableRead> read({required String key}) async {
    String? secureValue;
    Object? secureError;
    for (var attempt = 1; attempt <= readAttempts; attempt++) {
      try {
        secureValue = await _secure.read(key: key);
        secureError = null;
        break;
      } catch (e) {
        secureError = e;
        if (attempt < readAttempts) {
          await Future<void>.delayed(_backoffStep * attempt);
        }
      }
    }
    if (secureError != null) {
      debugPrint('[Store] secure read failed for $key '
          '(${readAttempts} attempt(s)): $secureError');
    }

    String? mirrorValue;
    Object? mirrorError;
    try {
      final prefs = await SharedPreferences.getInstance();
      mirrorValue = prefs.getString(mirrorKeyFor(key));
    } catch (e) {
      mirrorError = e;
      debugPrint('[Store] mirror read failed for $key: $e');
    }

    String? value;
    if (secureValue != null && secureValue.isNotEmpty) {
      if (mirrorValue == null || mirrorValue.isEmpty) {
        value = secureValue;
      } else {
        value = stampOf(mirrorValue) > stampOf(secureValue)
            ? mirrorValue
            : secureValue;
      }
    } else if (mirrorValue != null && mirrorValue.isNotEmpty) {
      value = mirrorValue;
    }

    return DurableRead(
      value: value,
      secureError: secureError,
      mirrorError: mirrorError,
    );
  }

  /// Writes [value] to both stores. Returns whether the *secure* copy landed;
  /// the mirror result is reported separately because a mirror-only write is
  /// still a successful save (the next read finds it there).
  Future<bool> write({required String key, required String value}) async {
    var mirrorOk = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      mirrorOk = await prefs.setString(mirrorKeyFor(key), value);
      if (!mirrorOk) {
        debugPrint('[Store] mirror write rejected for $key');
      }
    } catch (e) {
      debugPrint('[Store] mirror write failed for $key: $e');
    }

    Object? last;
    for (var attempt = 1; attempt <= writeAttempts; attempt++) {
      try {
        await _secure.write(key: key, value: value);
        return true;
      } catch (e) {
        last = e;
        debugPrint('[Store] secure write attempt $attempt/$writeAttempts '
            'failed for $key: $e');
        if (attempt < writeAttempts) {
          await Future<void>.delayed(_backoffStep * attempt);
        }
      }
    }
    debugPrint('[Store] secure write gave up for $key — the mirror '
        '${mirrorOk ? "holds this copy" : "failed too"}: $last');
    return false;
  }
}
