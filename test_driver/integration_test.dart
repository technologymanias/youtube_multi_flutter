import 'package:integration_test/integration_test_driver.dart';

/// Driver entry for `flutter drive --target=integration_test/…`.
///
/// Kept separate from the test itself so the probe can also be run with
/// `flutter test integration_test/…` when the device is on USB (wireless
/// devices need mDNS port publication, which only `drive`/`run` expose).
Future<void> main() => integrationDriver();
