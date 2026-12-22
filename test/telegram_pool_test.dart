import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tg/tg.dart' as tg;

import 'package:flutter_app/services/telegram_service.dart';
import 'package:flutter_app/services/upload_scheduler.dart';

/// Socket that never talks to anything: the pool test only needs a `tg.Client`
/// to exist, never to reach Telegram.
class _FakeSocket implements tg.SocketAbstraction {
  @override
  Stream<Uint8List> get receiver => const Stream<Uint8List>.empty();

  @override
  Future<void> send(List<int> data) async {}
}

tg.Client _fakeClient() => tg.Client(
      socket: _FakeSocket(),
      obfuscation: tg.Obfuscation.random(false, 2),
      authorizationKey: tg.AuthorizationKey(1, List<int>.filled(256, 7), 0),
      idGenerator: tg.MessageIdGenerator(),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Telegram upload connection pool', () {
    test('defaults to 4 — same number as the concurrency default', () {
      final service = TelegramService(apiId: 1, apiHash: 'test');
      expect(UploadScheduler.defaultConcurrentUploads, 4);
      expect(service.uploadPoolSize, UploadScheduler.defaultConcurrentUploads);
    });

    test('opens one connection per upload slot — 4 means 4 sockets', () async {
      final service = TelegramService(apiId: 1, apiHash: 'test');
      var opened = 0;
      service.uploadLinkOpener = () async {
        opened++;
        return _fakeClient();
      };

      await service.fillPool();

      expect(opened, 4,
          reason: 'a concurrency of 4 must open 4 independent connections');
      expect(service.openedUploadConnections, 4);
      expect(service.openUploadLinks, 4);
    });

    test('follows the concurrency setting up and down', () async {
      final service = TelegramService(apiId: 1, apiHash: 'test');
      service.uploadLinkOpener = () async => _fakeClient();

      service.setUploadPoolSize(2);
      await service.fillPool();
      expect(service.uploadPoolSize, 2);
      expect(service.openUploadLinks, 2,
          reason: 'lowering the setting must retire the surplus connections');

      service.setUploadPoolSize(5);
      await service.fillPool();
      expect(service.uploadPoolSize, 5);
      expect(service.openUploadLinks, 5,
          reason: 'raising the setting must add connections');
      expect(service.openedUploadConnections, 5);
    });

    test('never opens fewer connections than the setting asks for', () async {
      final service = TelegramService(apiId: 1, apiHash: 'test');
      service.uploadLinkOpener = () async => _fakeClient();
      service.setUploadPoolSize(3);

      await service.fillPool();
      // Fill again: a pool that had stopped short the first time would show
      // the shortfall here instead of staying short forever.
      await service.fillPool();

      expect(service.openUploadLinks, 3);
      expect(service.openedUploadConnections, 3);
    });
  });
}
