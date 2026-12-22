import 'dart:async';
import 'dart:convert';

import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:flutter_app/services/media_index.dart';
import 'package:flutter_app/services/upload_cancel.dart';
import 'package:flutter_app/services/upload_scheduler.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Map<String, String> vault;

  setUp(() {
    vault = <String, String>{};
    FlutterSecureStoragePlatform.instance =
        TestFlutterSecureStoragePlatform(vault);
    // Every save also lands in the SharedPreferences mirror, and without
    // this mock each mirror access throws MissingPluginException across
    // two extra event-loop turns — which is enough to push a refill of a
    // just-freed upload slot past the single tick these tests allow.
    SharedPreferences.setMockInitialValues({});
  });

  Future<UploadScheduler> schedulerWith(List<String> titles,
      {UploadDestination destination = UploadDestination.telegram}) async {
    final scheduler = UploadScheduler();
    await scheduler.addJobs(
      [for (final t in titles) {'assetId': t, 'title': t}],
      'channel',
      'someone@example.com',
      destination: destination,
    );
    return scheduler;
  }

  /// Lets the fire-and-forget `_save()` that backs a verdict land in the
  /// in-memory vault before we assert on it.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 20));

  test('an upload only loses its badge when Telegram confirms it is gone',
      () async {
    final scheduler = await schedulerWith(['a', 'b', 'c']);
    expect(scheduler.jobs, hasLength(3));
    expect(scheduler.jobs.every(scheduler.isOnTelegram), isTrue);

    final ids = {for (final j in scheduler.jobs) j.title: j.id};

    // 'a' is confirmed deleted, 'b' is confirmed still there, 'c' is never
    // probed — an unverifiable probe must leave it alone.
    scheduler.applyTelegramVerdict(
      present: {ids['b']!},
      absent: {ids['a']!},
    );

    expect(scheduler.isOnTelegram(scheduler.jobs[0]), isFalse);
    expect(scheduler.isOnTelegram(scheduler.jobs[1]), isTrue);
    expect(scheduler.isOnTelegram(scheduler.jobs[2]), isTrue);
  });

  test('a later round that finds the message again restores the badge',
      () async {
    final scheduler = await schedulerWith(['a']);
    final id = scheduler.jobs.single.id;

    scheduler.applyTelegramVerdict(absent: {id}, present: const {});
    expect(scheduler.isOnTelegram(scheduler.jobs.single), isFalse);

    scheduler.applyTelegramVerdict(present: {id}, absent: const {});
    expect(scheduler.isOnTelegram(scheduler.jobs.single), isTrue);
  });

  test('an empty verdict is a no-op and does not notify listeners', () async {
    final scheduler = await schedulerWith(['a']);
    var notifications = 0;
    scheduler.addListener(() => notifications++);

    scheduler.applyTelegramVerdict(
        present: const {}, absent: const {});

    expect(notifications, 0);
  });

  test('the verdict survives an app restart', () async {
    final scheduler = await schedulerWith(['a', 'b']);
    final first = scheduler.jobs.first.id;

    scheduler.applyTelegramVerdict(absent: {first}, present: const {});
    await settle();

    final relaunched = UploadScheduler();
    await relaunched.load();

    expect(relaunched.jobs, hasLength(2));
    expect(relaunched.isOnTelegram(relaunched.jobs.first), isFalse);
    expect(relaunched.isOnTelegram(relaunched.jobs.last), isTrue);
  });

  test('re-uploading clears the verdict, and that also persists', () async {
    final scheduler = await schedulerWith(['a']);
    final id = scheduler.jobs.single.id;

    scheduler.applyTelegramVerdict(absent: {id}, present: const {});
    await settle();
    scheduler.clearDeletedOnTelegram(id);
    await settle();

    final relaunched = UploadScheduler();
    await relaunched.load();
    expect(relaunched.isOnTelegram(relaunched.jobs.single), isTrue);
  });

  test('verdicts for jobs that no longer exist are dropped on load', () async {
    final scheduler = await schedulerWith(['a']);
    final id = scheduler.jobs.single.id;
    scheduler.applyTelegramVerdict(absent: {id}, present: const {});
    await settle();

    // Wipe the jobs but keep the verdict, as an older build would have
    // written it — loading must not resurrect a ghost entry.
    final decoded = (await _readJobs(vault))!;
    decoded['jobs'] = <dynamic>[];
    vault['upload_queue'] = _encodeJobs(decoded);

    final relaunched = UploadScheduler();
    await relaunched.load();
    expect(relaunched.jobs, isEmpty);
  });

  test('a legacy job-list blob still loads', () async {
    final job = UploadJob(
      id: 'legacy',
      assetId: 'asset',
      title: 'Legacy title',
      status: JobStatus.completed,
      destination: UploadDestination.telegram,
    );
    vault['upload_queue'] = jsonEncode([job.toJson()]);

    final scheduler = UploadScheduler();
    await scheduler.load();

    expect(scheduler.jobs, hasLength(1));
    expect(scheduler.jobs.single.id, 'legacy');
    // Nothing recorded about it, so the badge starts on and waits for a
    // real check against Telegram.
    expect(scheduler.isOnTelegram(scheduler.jobs.single), isTrue);
  });

  test('a YouTube badge only falls when YouTube confirms the video is gone',
      () async {
    final scheduler = await schedulerWith(['a', 'b', 'c'],
        destination: UploadDestination.youtube);
    expect(scheduler.jobs, hasLength(3));
    expect(scheduler.jobs.every(scheduler.isOnYoutube), isTrue);
    // A YouTube-only upload never had a Telegram copy, so its TG badge must
    // stay off no matter what the YouTube probe says.
    expect(scheduler.jobs.any(scheduler.isOnTelegram), isFalse);

    final ids = {for (final j in scheduler.jobs) j.title: j.id};
    scheduler.applyYoutubeVerdict(
      present: {ids['b']!},
      absent: {ids['a']!},
    );

    expect(scheduler.isOnYoutube(scheduler.jobs[0]), isFalse);
    expect(scheduler.isOnYoutube(scheduler.jobs[1]), isTrue);
    expect(scheduler.isOnYoutube(scheduler.jobs[2]), isTrue);
  });

  test('the YouTube verdict survives an app restart', () async {
    final scheduler = await schedulerWith(['a', 'b'],
        destination: UploadDestination.youtube);
    final first = scheduler.jobs.first.id;

    scheduler.applyYoutubeVerdict(absent: {first}, present: const {});
    await settle();

    final relaunched = UploadScheduler();
    await relaunched.load();

    expect(relaunched.jobs, hasLength(2));
    expect(relaunched.isOnYoutube(relaunched.jobs.first), isFalse);
    expect(relaunched.isOnYoutube(relaunched.jobs.last), isTrue);
  });

  test('re-uploading a video restores its YouTube badge', () async {
    final scheduler = await schedulerWith(['a'],
        destination: UploadDestination.youtube);
    final id = scheduler.jobs.single.id;

    scheduler.applyYoutubeVerdict(absent: {id}, present: const {});
    expect(scheduler.isOnYoutube(scheduler.jobs.single), isFalse);

    scheduler.clearDeletedOnYoutube(id);
    expect(scheduler.isOnYoutube(scheduler.jobs.single), isTrue);
  });

  test('a due YouTube job waits while today is at the daily cap', () async {
    // 15 fit today, the 16th rolls onto tomorrow — the same split addJobs
    // makes when the queue is longer than one day.
    final scheduler = await schedulerWith(
      [for (var i = 0; i < 16; i++) 'v$i'],
      destination: UploadDestination.youtube,
    );
    expect(scheduler.jobs.where((j) => j.status == JobStatus.pending),
        hasLength(15));
    final rolled =
        scheduler.jobs.firstWhere((j) => j.status == JobStatus.scheduled);
    expect(rolled.status, JobStatus.scheduled);

    // Its day has not arrived, so nothing moves yet.
    expect(scheduler.promoteDueScheduled(), isFalse);
    expect(rolled.status, JobStatus.scheduled);

    // Pretend the app was closed over the night that held it back, so the
    // job is overdue from yesterday rather than merely due today.
    rolled.scheduledDate = DateTime.now().subtract(const Duration(days: 1));
    await settle();

    // Today still has 15 jobs against it, so the cap holds the rolled job
    // back rather than dumping two days of uploads into one morning.
    expect(scheduler.promoteDueScheduled(), isFalse);
    expect(rolled.status, JobStatus.scheduled);

    // Dropping one of today's jobs frees exactly one slot, which the rolled
    // job then takes.
    final todayJob =
        scheduler.jobs.firstWhere((j) => j.status == JobStatus.pending);
    await scheduler.remove(todayJob.id);
    expect(scheduler.promoteDueScheduled(), isTrue);
    expect(rolled.status, JobStatus.pending);
    expect(rolled.scheduledDate, isNull);
  });

  group('the YouTube sync queue cap', () {
    test('the cap is five days at the daily limit', () {
      expect(UploadScheduler.youtubeSyncDays, 5);
      expect(UploadScheduler.youtubeSyncQueueCap, 75);
      expect(
        UploadScheduler.youtubeSyncQueueCap,
        UploadScheduler.youtubeDailyLimit * UploadScheduler.youtubeSyncDays,
      );
    });

    test('queued YouTube work counts pending, in-flight and scheduled',
        () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 16; i++) 'v$i'],
        destination: UploadDestination.youtube,
      );
      // 15 still to go today plus the 16th rolled onto tomorrow: all of it
      // is work the queue still owes YouTube, so all of it holds room.
      expect(scheduler.queuedYoutubeCount(), 16);

      // Finishing work is what frees a slot for the next sync pass to fill.
      await scheduler.markCompleted(scheduler.jobs.first.id);
      expect(scheduler.queuedYoutubeCount(), 15);
    });

    test('a failed YouTube job keeps holding its room', () async {
      // A failure is still queued work: it sits in the queue waiting for
      // its Retry, and the queue refuses to accept the same file a second
      // time anyway — so counting it keeps the window at a fixed size
      // instead of letting failures pile up past the cap.
      final scheduler =
          await schedulerWith(['a'], destination: UploadDestination.youtube);
      expect(scheduler.queuedYoutubeCount(), 1);

      await scheduler.markFailed(scheduler.jobs.single.id, 'boom');
      expect(scheduler.queuedYoutubeCount(), 1);
    });

    test('Telegram work never eats into the YouTube window', () async {
      final scheduler = await schedulerWith(['a', 'b']);
      expect(scheduler.queuedYoutubeCount(), 0);
    });
  });

  test('a due Telegram job promotes even when YouTube is at its cap',
      () async {
    final scheduler = await schedulerWith(
      [for (var i = 0; i < 15; i++) 'y$i'],
      destination: UploadDestination.youtube,
    );
    await scheduler.addJobs(
      [
        {'assetId': 'photo', 'title': 'photo'}
      ],
      'channel',
      'someone@example.com',
      destination: UploadDestination.telegram,
    );
    final telegramJob = scheduler.jobs.last;
    telegramJob.status = JobStatus.scheduled;
    telegramJob.scheduledDate = DateTime.now().subtract(const Duration(minutes: 1));
    await settle();

    // Telegram has no daily quota, so a full YouTube day must not hold it
    // back.
    expect(scheduler.promoteDueScheduled(), isTrue);
    expect(telegramJob.status, JobStatus.pending);
    expect(scheduler.jobs.where((j) => j.status == JobStatus.scheduled),
        isEmpty);
  });

  test('a folder upload tags every job with the folder, on both sides',
      () async {
    final scheduler = UploadScheduler();
    await scheduler.addJobs(
      [{'assetId': 'a', 'title': 'A'}],
      'channel',
      'someone@example.com',
      destination: UploadDestination.telegram,
      folder: 'Trip 2026',
    );
    await scheduler.addJobs(
      [{'assetId': 'a', 'title': 'A'}],
      'channel',
      'someone@example.com',
      destination: UploadDestination.youtube,
      folder: 'Trip 2026',
    );

    expect(scheduler.jobs, hasLength(2));
    expect([for (final j in scheduler.jobs) j.folder],
        ['Trip 2026', 'Trip 2026']);
    expect(scheduler.jobsInFolder('Trip 2026'), hasLength(2));
    expect(scheduler.folders, ['Trip 2026']);
    await settle();
  });

  test('one asset holds a Telegram job and a YouTube job side by side',
      () async {
    // The "upload to both" path queues the same selection twice, once per
    // destination; coverage is checked per side, so the first pass must not
    // make the second one look redundant.
    final scheduler = UploadScheduler();
    await scheduler.addJobs(
      [{'assetId': 'a', 'title': 'A'}],
      'channel',
      'someone@example.com',
      destination: UploadDestination.telegram,
    );
    await scheduler.addJobs(
      [{'assetId': 'a', 'title': 'A'}],
      'channel',
      'someone@example.com',
      destination: UploadDestination.youtube,
    );

    expect(scheduler.jobs, hasLength(2));
    expect(
        [for (final j in scheduler.jobs) j.destination],
        [UploadDestination.telegram, UploadDestination.youtube]);
    expect(scheduler.jobs.every((j) => j.status == JobStatus.pending), isTrue);
    await settle();
  });

  test('a paused queue claims nothing, and the pause survives a restart',
      () async {
    final scheduler = await schedulerWith(['a', 'b']);
    await scheduler.setPaused(true);

    expect(scheduler.paused, isTrue);
    expect(scheduler.claimNext(), isNull);
    // Pausing must not disturb the jobs themselves — they are still there,
    // just not runnable.
    expect(scheduler.jobs.every((j) => j.status == JobStatus.pending), isTrue);
    expect((await _readJobs(vault))?['paused'], isTrue);

    final reloaded = UploadScheduler();
    await reloaded.load();
    expect(reloaded.paused, isTrue);
    expect(reloaded.claimNext(), isNull);

    await reloaded.setPaused(false);
    expect(reloaded.paused, isFalse);
    expect(reloaded.claimNext()?.title, 'a');
    await settle();
    expect((await _readJobs(vault))?['paused'], isFalse);
  });

  group('concurrency setting', () {
    test('defaults to 4 — parallel out of the box', () async {
      final scheduler = await schedulerWith(['a']);
      expect(scheduler.concurrentUploads, UploadScheduler.defaultConcurrentUploads);
      expect(UploadScheduler.defaultConcurrentUploads, 4);
      await settle();
    });

    test('clamps out-of-range values into 1..maxConcurrentUploads', () async {
      final scheduler = await schedulerWith(['a']);

      await scheduler.setConcurrentUploads(0);
      expect(scheduler.concurrentUploads, 1,
          reason: '0 would stall the funnel forever');

      await scheduler.setConcurrentUploads(99);
      expect(scheduler.concurrentUploads, UploadScheduler.maxConcurrentUploads,
          reason: 'each slot holds a whole video in RAM');

      await scheduler.setConcurrentUploads(3);
      expect(scheduler.concurrentUploads, 3);
      await settle();
    });

    test('survives a restart', () async {
      final scheduler = await schedulerWith(['a']);
      await scheduler.setConcurrentUploads(3);
      await settle();
      expect((await _readJobs(vault))?['concurrentUploads'], 3);

      final reloaded = UploadScheduler();
      await reloaded.load();
      expect(reloaded.concurrentUploads, 3);
      await settle();
    });

    test('a saved serial default from before this version is bumped to 4',
        () async {
      // The exact blob old builds wrote: concurrency 1 with no version
      // marker — the serial default, whether or not the user chose it.
      vault['upload_queue'] = jsonEncode({
        'jobs': const <dynamic>[],
        'paused': false,
        'concurrentUploads': 1,
      });

      final reloaded = UploadScheduler();
      await reloaded.load();
      expect(reloaded.concurrentUploads, 4,
          reason: 'a legacy queue must come back parallel, not serial');
      await settle();
    });

    test('a serial pick made after this version is honoured on restart',
        () async {
      final scheduler = await schedulerWith(['a']);
      await scheduler.setConcurrentUploads(1);
      await settle();

      final reloaded = UploadScheduler();
      await reloaded.load();
      expect(reloaded.concurrentUploads, 1,
          reason: 'an explicit choice is not a legacy default');
      await settle();
    });

    test('notifies listeners only on an actual change', () async {
      final scheduler = await schedulerWith(['a']);
      await settle();
      var notifications = 0;
      scheduler.addListener(() => notifications++);

      await scheduler.setConcurrentUploads(UploadScheduler.defaultConcurrentUploads);
      expect(notifications, 0,
          reason: 'setting the same value must not re-kick the funnel');

      await scheduler.setConcurrentUploads(2);
      expect(notifications, 1,
          reason: 'raising it must wake the queue to fill the new slot');

      await scheduler.setConcurrentUploads(2);
      expect(notifications, 1);
      await settle();
    });
  });

  group('the live queue exposes only as many Active rows as slots', () {
    test('a deep backlog opens at `concurrentUploads` rows, not at its length',
        () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 100; i++) 'v$i'],
        destination: UploadDestination.telegram,
      );
      await scheduler.setConcurrentUploads(2);

      expect(scheduler.pendingCount, 100);
      expect(scheduler.activeWindow, hasLength(2),
          reason: 'the funnel only ever runs two, so only two are Active');
      expect(scheduler.waitingJobs, hasLength(98),
          reason: 'the backlog waits its turn — nothing is dropped');
      await settle();
    });

    test('a finished job leaves the window and the next waiting one slides in',
        () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 6; i++) 'v$i'],
        destination: UploadDestination.telegram,
      );
      await scheduler.setConcurrentUploads(2);

      final gates = <String, Completer<void>>{};
      final started = <String>[];
      scheduler.attachRunner((job) async {
        started.add(job.title);
        final gate = Completer<void>();
        gates[job.title] = gate;
        await gate.future;
        await scheduler.markCompleted(job.id);
      });
      await Future<void>.delayed(Duration.zero);

      expect(started, ['v0', 'v1']);
      expect(scheduler.activeWindow.map((j) => j.title), ['v0', 'v1']);
      expect(scheduler.waitingJobs, hasLength(4));

      gates['v0']!.complete();
      await Future<void>.delayed(Duration.zero);

      expect(started, ['v0', 'v1', 'v2'],
          reason: 'one finished, so exactly one waiting job moves up');
      expect(scheduler.activeWindow.map((j) => j.title), ['v1', 'v2']);
      expect(scheduler.waitingJobs.map((j) => j.title), ['v3', 'v4', 'v5']);

      // Drain the rest. Each finish hands its slot to the next waiting job,
      // which opens a gate of its own — so keep completing whatever is open
      // until the backlog is empty.
      for (var i = 0; i < 8 && scheduler.completedCount < 6; i++) {
        for (final gate in gates.values) {
          if (!gate.isCompleted) gate.complete();
        }
        await settle();
      }
      expect(scheduler.completedCount, 6);
      expect(scheduler.activeWindow, isEmpty);
      expect(scheduler.waitingJobs, isEmpty);
    });

    test('a running job stays in the window even if the setting is lowered',
        () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 4; i++) 'v$i'],
        destination: UploadDestination.youtube,
      );
      await scheduler.setConcurrentUploads(3);
      scheduler.attachRunner((job) => Completer<void>().future);
      await Future<void>.delayed(Duration.zero);
      expect(scheduler.uploadingCount, 3);

      await scheduler.setConcurrentUploads(1);
      // Lowering the setting stops *new* claims; it cannot cancel files
      // already on the wire. All three must therefore stay visible instead
      // of being hidden behind a window that only says one.
      expect(scheduler.activeWindow, hasLength(3));
      expect(scheduler.waitingJobs, hasLength(1));
      await settle();
    });
  });

  group('YouTube is claimed ahead of Telegram until the day is used up', () {
    Future<UploadScheduler> queued({
      required int youtube,
      bool telegram = true,
    }) async {
      final scheduler = UploadScheduler();
      if (youtube > 0) {
        await scheduler.addJobs(
          [
            for (var i = 0; i < youtube; i++) {'assetId': 'y$i', 'title': 'y$i'}
          ],
          'channel',
          'someone@example.com',
          destination: UploadDestination.youtube,
        );
      }
      if (telegram) {
        await scheduler.addJobs(
          [
            {'assetId': 'tg', 'title': 'tg'}
          ],
          'channel',
          'someone@example.com',
          destination: UploadDestination.telegram,
        );
      }
      return scheduler;
    }

    test('a queued YouTube job runs before an equally queued Telegram job',
        () async {
      // Telegram is added first: insertion order must not decide priority.
      final scheduler = await queued(youtube: 1);
      expect(scheduler.claimNext()?.destination, UploadDestination.youtube);
      await settle();
    });

    test('with no YouTube waiting, Telegram is claimed at once', () async {
      final scheduler = await queued(youtube: 0);
      expect(scheduler.claimNext()?.destination, UploadDestination.telegram);
      await settle();
    });

    test('every free slot goes to YouTube before Telegram gets one',
        () async {
      // Telegram queued first, twice — insertion order must not decide who
      // gets a slot when several open at the same time.
      final scheduler = UploadScheduler();
      await scheduler.addJobs(
        [
          {'assetId': 'tg1', 'title': 'tg1'},
          {'assetId': 'tg2', 'title': 'tg2'},
        ],
        'channel',
        'someone@example.com',
        destination: UploadDestination.telegram,
      );
      await scheduler.addJobs(
        [
          for (var i = 0; i < 4; i++) {'assetId': 'y$i', 'title': 'y$i'}
        ],
        'channel',
        'someone@example.com',
        destination: UploadDestination.youtube,
      );
      await scheduler.setConcurrentUploads(4);

      final started = <UploadDestination>[];
      scheduler.attachRunner((job) {
        started.add(job.destination);
        return Completer<void>().future;
      });
      await Future<void>.delayed(Duration.zero);

      expect(started, hasLength(4));
      expect(started.every((d) => d == UploadDestination.youtube), isTrue,
          reason: 'a Telegram job may only start once no waiting YouTube '
              'job is claimable');
      await settle();
    });

    test('the 15th YouTube job still runs, then Telegram starts', () async {
      final scheduler = await queued(youtube: 15);

      // 14 spent — YouTube keeps winning the claim.
      for (var i = 0; i < 14; i++) {
        final job = scheduler.claimNext();
        expect(job?.uploadedToYoutube, isTrue, reason: 'claim #$i');
        await scheduler.markCompleted(job!.id);
      }

      // The 15th still fits: 14 used is below the cap.
      final last = scheduler.claimNext();
      expect(last?.uploadedToYoutube, isTrue);
      await scheduler.markCompleted(last!.id);

      // Budget gone — Telegram is what starts now.
      expect(scheduler.claimNext()?.destination, UploadDestination.telegram);
      await settle();
    });

    test(
        'a YouTube job left over at 15 stays pending instead of taking '
        'the Telegram slot', () async {
      final scheduler = await queued(youtube: 16);

      for (var i = 0; i < 15; i++) {
        final job = scheduler.claimNext();
        expect(job?.uploadedToYoutube, isTrue);
        await scheduler.markCompleted(job!.id);
      }

      // addJobs pushed the 16th to tomorrow; force it back to pending so the
      // quota gate — not the schedule — is what holds it back.
      final leftover = scheduler.scheduledJobs.single;
      await scheduler.resumePending(leftover.id);

      expect(scheduler.claimNext()?.destination, UploadDestination.telegram);
      // Blocked, not lost: it is still there for tomorrow's fresh budget.
      expect(
          scheduler.jobs.firstWhere((j) => j.id == leftover.id).status,
          JobStatus.pending);
      await settle();
    });
  });

  group('the upload engine fills every slot the setting allows', () {
    test('as many jobs run at once as the setting allows, and a finished '
        'one hands its slot straight to the next', () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 5; i++) 'v$i'],
        destination: UploadDestination.youtube,
      );
      await scheduler.setConcurrentUploads(3);

      final started = <String>[];
      final gates = <String, Completer<void>>{};
      scheduler.attachRunner((job) async {
        started.add(job.title);
        final gate = Completer<void>();
        gates[job.title] = gate;
        await gate.future;
        await scheduler.markCompleted(job.id);
      });
      await Future<void>.delayed(Duration.zero);

      // Three slots, three jobs in flight — not one waiting for the first.
      expect(started, ['v0', 'v1', 'v2']);
      expect(scheduler.uploadingCount, 3);
      expect(scheduler.activeUploads, 3);

      gates['v0']!.complete();
      await Future<void>.delayed(Duration.zero);
      expect(started, ['v0', 'v1', 'v2', 'v3'],
          reason: 'a freed slot must be refilled without waiting for the '
              'rest of the queue to drain');
      expect(scheduler.activeUploads, 3);

      // Raising the setting tops the new slots up immediately, not when the
      // uploads already running happen to finish.
      await scheduler.setConcurrentUploads(5);
      expect(started, hasLength(5));
      expect(scheduler.activeUploads, 4,
          reason: 'every job still running holds a slot — v0 already '
              'finished, so four rather than five');

      for (final gate in gates.values) {
        if (!gate.isCompleted) gate.complete();
      }
      await settle();
      expect(scheduler.activeUploads, 0);
      expect(scheduler.uploadingCount, 0);
      expect(scheduler.completedCount, 5);
    });

    test('Telegram jobs fill every slot — each gets a connection of its own',
        () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 3; i++) 't$i'],
        destination: UploadDestination.telegram,
      );
      await scheduler.setConcurrentUploads(4);

      final started = <String>[];
      scheduler.attachRunner((job) {
        started.add(job.title);
        return Completer<void>().future;
      });
      await Future<void>.delayed(Duration.zero);

      expect(started, ['t0', 't1', 't2'],
          reason: 'Telegram now opens one connection per upload, so the '
              'setting applies to it exactly as it does to YouTube');
      expect(scheduler.activeUploads, 3);
      await settle();
    });

    test('a paused queue claims nothing, and resuming starts the slots again',
        () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 3; i++) 'v$i'],
        destination: UploadDestination.youtube,
      );
      await scheduler.setConcurrentUploads(3);
      await scheduler.setPaused(true);

      var started = 0;
      scheduler.attachRunner((job) {
        started++;
        return Completer<void>().future;
      });
      await Future<void>.delayed(Duration.zero);
      expect(started, 0, reason: 'pause gates the engine, not just the page');

      await scheduler.setPaused(false);
      expect(started, 3);
      await settle();
    });

    test('pausing stops the uploads already running, and resume restarts '
        'them', () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 5; i++) 'v$i'],
        destination: UploadDestination.youtube,
      );
      await scheduler.setConcurrentUploads(3);

      final runs = <String>[];
      var swallowTheCancel = false;
      scheduler.attachRunner((job) async {
        runs.add(job.title);
        // Real runners poll between pieces and unwind by throwing
        // UploadCancelled — but a runner that simply returns is legitimate
        // too, and the engine has to put the job back in line either way.
        while (!scheduler.isCancelRequested(job.id)) {
          await Future<void>.delayed(Duration.zero);
        }
        if (!swallowTheCancel) throw const UploadCancelled();
      });
      await Future<void>.delayed(Duration.zero);
      expect(runs, ['v0', 'v1', 'v2']);
      expect(scheduler.activeUploads, 3);

      await scheduler.setPaused(true);
      await settle();

      expect(runs, ['v0', 'v1', 'v2'],
          reason: 'a paused queue starts nothing new');
      expect(scheduler.activeUploads, 0,
          reason: 'no slot may stay held by an upload the queue stopped');
      expect(scheduler.jobs.where((j) => j.status == JobStatus.uploading),
          isEmpty);
      expect(scheduler.failedJobs, isEmpty,
          reason: 'a pause is not a failure');
      expect(scheduler.jobs.where((j) => j.status == JobStatus.pending),
          hasLength(5),
          reason: 'the three stopped jobs go back in line for resume');

      // Restart — this round the runner swallows the signal. The engine
      // must still recognise the cancel rather than strand the job as
      // "uploading" forever.
      swallowTheCancel = true;
      await scheduler.setPaused(false);
      await settle();
      expect(runs, hasLength(6),
          reason: 'resume fills the three slots again');
      expect(scheduler.activeUploads, 3);

      await scheduler.setPaused(true);
      await settle();
      expect(scheduler.jobs.where((j) => j.status == JobStatus.uploading),
          isEmpty,
          reason: 'a swallowed cancel still puts the job back in line');
      expect(scheduler.activeUploads, 0);
      expect(scheduler.failedJobs, isEmpty);
    });

    test('jobs a dead run left behind are reclaimed instead of squatting on '
        "today's YouTube budget", () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 15; i++) 'y$i'],
        destination: UploadDestination.youtube,
      );
      // The shape a crash leaves on disk: every job still marked uploading,
      // with no runner anywhere holding a reference to it.
      for (final job in scheduler.jobs) {
        job.status = JobStatus.uploading;
      }
      await settle();

      // The point of this test is the reclaim, not the slot count — pin the
      // engine to serial so the assertions below are about ownership.
      await scheduler.setConcurrentUploads(1);

      var started = 0;
      scheduler.attachRunner((job) {
        started++;
        return Completer<void>().future;
      });
      await Future<void>.delayed(Duration.zero);

      // Without reclaiming, those 15 ghosts would read as a fully spent day
      // and Telegram would be claimed while YouTube's queue sat untouched.
      expect(started, 1, reason: 'the engine runs the reclaimed work');
      expect(scheduler.jobs.where((j) => j.status == JobStatus.uploading),
          hasLength(1),
          reason: 'only the job the engine actually owns may be uploading');
      expect(scheduler.todayYoutubeCountForChannel('channel'), 0);
      await settle();
    });
  });

  group('the same file is never queued twice', () {
    Future<List<String>> add(
      UploadScheduler scheduler,
      String assetId, {
      required UploadDestination destination,
    }) =>
        scheduler.addJobs(
          [
            {'assetId': assetId, 'title': assetId},
          ],
          'channel',
          'someone@example.com',
          destination: destination,
        );

    test('an asset already waiting in the queue is not added again, but the '
        'other destination still is', () async {
      final scheduler = await schedulerWith(
        ['dup-a'],
        destination: UploadDestination.youtube,
      );

      expect(await add(scheduler, 'dup-a', destination: UploadDestination.youtube),
          isEmpty,
          reason: 'it is already queued for YouTube');
      expect(scheduler.jobs, hasLength(1));

      expect(await add(scheduler, 'dup-a', destination: UploadDestination.telegram),
          ['dup-a'],
          reason: 'coverage is per destination — a Telegram job must not '
              'disqualify the same file from going to YouTube');
      expect(scheduler.jobs, hasLength(2));
    });

    test('the same file listed twice in one batch gets exactly one job',
        () async {
      final scheduler = UploadScheduler();
      final added = await scheduler.addJobs(
        [
          {'assetId': 'dup-b', 'title': 'dup-b'},
          {'assetId': 'dup-b', 'title': 'dup-b (second listing)'},
        ],
        'channel',
        'someone@example.com',
        destination: UploadDestination.youtube,
      );
      expect(added, ['dup-b']);
      expect(scheduler.jobs, hasLength(1));
    });

    test('a finished upload blocks re-queueing until its copy is verified '
        'gone', () async {
      final scheduler = await schedulerWith(
        ['dup-c'],
        destination: UploadDestination.youtube,
      );
      final job = scheduler.jobs.single;
      await scheduler.markCompleted(job.id, youtubeVideoId: 'yt-dup-c');

      expect(await add(scheduler, 'dup-c', destination: UploadDestination.youtube),
          isEmpty,
          reason: 'the video is on YouTube already');

      // ...until verification confirms the copy was deleted, which is what
      // makes a re-upload of that file legal again.
      scheduler.applyYoutubeVerdict(present: const {}, absent: {job.id});
      expect(await add(scheduler, 'dup-c', destination: UploadDestination.youtube),
          ['dup-c'],
          reason: 'a deleted copy must never block re-uploading the file');
      expect(scheduler.jobs, hasLength(2));
    });

    test('an upload the media index remembers stays out even after the queue '
        'is cleared', () async {
      // The shape a clear-all leaves behind: no jobs at all, but the index
      // still knows the file went to YouTube — which is exactly when a
      // re-sync used to re-queue everything.
      final index = MediaIndex.instance;
      await index.ensureLoaded();
      final identity =
          await index.resolveOrCreate(assetId: 'dup-d', title: 'Dup D');
      await index.link(uuid: identity.uuid, youtubeVideoId: 'yt-dup-d');

      final scheduler = UploadScheduler();
      expect(await add(scheduler, 'dup-d', destination: UploadDestination.youtube),
          isEmpty,
          reason: 'a cleared queue must not turn the next sync into a '
              're-upload of everything already sent');
      expect(scheduler.jobs, isEmpty);

      // Telegram is its own side and stays unaffected by the YouTube id.
      expect(await add(scheduler, 'dup-d', destination: UploadDestination.telegram),
          ['dup-d']);
      expect(scheduler.jobs, hasLength(1));
    });

    test('clear all empties the queue and stops what was running', () async {
      final scheduler = await schedulerWith(
        [for (var i = 0; i < 4; i++) 'clr$i'],
        destination: UploadDestination.youtube,
      );
      await scheduler.setConcurrentUploads(2);

      scheduler.attachRunner((job) async {
        while (!scheduler.isCancelRequested(job.id)) {
          await Future<void>.delayed(Duration.zero);
        }
        throw const UploadCancelled();
      });
      await Future<void>.delayed(Duration.zero);
      expect(scheduler.activeUploads, 2);

      await scheduler.clearAll();
      await settle();

      expect(scheduler.jobs, isEmpty);
      expect(scheduler.activeUploads, 0,
          reason: 'the stopped uploads must release their slots');
      expect(scheduler.pendingCount, 0);
      expect(scheduler.uploadingCount, 0);
    });
  });

  group('statistics are counted per account', () {
    Future<UploadScheduler> completedFor(
      List<({String channel, String email})> owners, {
      UploadDestination destination = UploadDestination.youtube,
    }) async {
      final scheduler = UploadScheduler();
      // Distinct asset ids: these tests are about *statistics*, and the
      // queue would (rightly) refuse to add the same file twice — that
      // refusal has its own tests.
      var n = 0;
      for (final owner in owners) {
        await scheduler.addJobs(
          [
            {
              'assetId': '${owner.email}-${owner.channel}-${n++}',
              'title': '${owner.email}-${owner.channel}',
            }
          ],
          owner.channel,
          owner.email,
          destination: destination,
        );
        await scheduler.markCompleted(scheduler.jobs.last.id);
      }
      return scheduler;
    }

    test("today's YouTube uploads are per channel, not per device", () async {
      final scheduler = await completedFor([
        (channel: 'channel-a', email: 'a@example.com'),
        (channel: 'channel-a', email: 'a@example.com'),
        (channel: 'channel-b', email: 'a@example.com'),
      ]);

      expect(scheduler.todayYoutubeCountForChannel('channel-a'), 2);
      expect(scheduler.todayYoutubeCountForChannel('channel-b'), 1);
      expect(scheduler.todayYoutubeCountForChannel(null), 3);
      expect(scheduler.todayYoutubeCount, 3);
    });

    test('total uploads are per Google account', () async {
      final scheduler = await completedFor([
        (channel: 'channel-a', email: 'a@example.com'),
        (channel: 'channel-a', email: 'b@example.com'),
      ]);

      expect(scheduler.completedCountForAccount('a@example.com'), 1);
      expect(scheduler.completedCountForAccount('b@example.com'), 1);
      expect(scheduler.completedCountForAccount(null), 2);
    });

    test("today's Telegram uploads are per phone-number account", () async {
      final scheduler = await completedFor(
        [
          (channel: 'channel-a', email: 'a@example.com'),
          (channel: 'channel-a', email: 'a@example.com'),
        ],
        destination: UploadDestination.telegram,
      );
      await scheduler.markCompleted(scheduler.jobs[0].id,
          telegramAccountId: '+111');
      await scheduler.markCompleted(scheduler.jobs[1].id,
          telegramAccountId: '+222');

      expect(scheduler.todayTelegramCountForAccount('+111'), 1);
      expect(scheduler.todayTelegramCountForAccount('+222'), 1);
      expect(scheduler.todayTelegramCountForAccount('+333'), 0);
      expect(scheduler.todayTelegramCountForAccount(null), 2);
    });

    test('the Telegram backlog ratio is done out of everything owed',
        () async {
      final scheduler = UploadScheduler();
      await scheduler.addJobs(
        [for (var i = 0; i < 5; i++) {'assetId': 'tg-$i', 'title': 'tg-$i'}],
        'channel',
        'a@example.com',
        destination: UploadDestination.telegram,
      );
      expect(scheduler.telegramSyncProgressForAccount(null), (0, 5));

      // The number the queue page redraws on every finished upload.
      await scheduler.markCompleted(scheduler.jobs[0].id);
      expect(scheduler.telegramSyncProgressForAccount(null), (1, 5));
      await scheduler.markCompleted(scheduler.jobs[1].id);
      expect(scheduler.telegramSyncProgressForAccount(null), (2, 5));

      // Nobody owes Telegram a file that failed until it is retried, so a
      // failure leaves both halves of the ratio rather than only the total.
      await scheduler.markFailed(scheduler.jobs[2].id, 'boom');
      expect(scheduler.telegramSyncProgressForAccount(null), (2, 4));

      // YouTube is a different backlog and never moves this number.
      await scheduler.addJobs(
        [
          {'assetId': 'yt', 'title': 'yt'}
        ],
        'channel',
        'a@example.com',
        destination: UploadDestination.youtube,
      );
      expect(scheduler.telegramSyncProgressForAccount(null), (2, 4));
    });

    test('the Telegram backlog ratio follows the phone number signed in',
        () async {
      final scheduler = await completedFor(
        [
          (channel: 'channel-a', email: 'a@example.com'),
          (channel: 'channel-a', email: 'a@example.com'),
        ],
        destination: UploadDestination.telegram,
      );
      await scheduler.markCompleted(scheduler.jobs[0].id,
          telegramAccountId: '+111');
      await scheduler.markCompleted(scheduler.jobs[1].id,
          telegramAccountId: '+222');
      await scheduler.addJobs(
        [
          {'assetId': 'more', 'title': 'more'}
        ],
        'channel',
        'a@example.com',
        destination: UploadDestination.telegram,
      );

      // A job stamped with someone else's number is not this number's
      // backlog; a job not stamped yet is every number's until it is.
      expect(scheduler.telegramSyncProgressForAccount('+111'), (1, 2));
      expect(scheduler.telegramSyncProgressForAccount('+333'), (0, 1));
      expect(scheduler.telegramSyncProgressForAccount(null), (2, 3));
    });

    test('the account an upload belongs to survives a restart', () async {
      final scheduler = await completedFor(
        [(channel: 'channel-a', email: 'a@example.com')],
        destination: UploadDestination.telegram,
      );
      await scheduler.markCompleted(scheduler.jobs.single.id,
          telegramAccountId: '+111');
      await settle();

      final relaunched = UploadScheduler();
      await relaunched.load();

      expect(relaunched.jobs.single.telegramAccountId, '+111');
      expect(relaunched.todayTelegramCountForAccount('+111'), 1);
      expect(relaunched.todayTelegramCountForAccount('+222'), 0);
    });

    test('uploads recorded before accounts were known join the signed-in '
        'one, once', () async {
      final scheduler = await completedFor(
        [
          (channel: 'channel-a', email: 'a@example.com'),
          (channel: 'channel-a', email: 'a@example.com'),
        ],
        destination: UploadDestination.telegram,
      );
      // Nothing recorded on either job — the shape an upgrade starts with.
      expect(scheduler.jobs.every((j) => j.telegramAccountId.isEmpty), isTrue);

      scheduler.attributeLegacyTelegramJobs('+111');
      expect(scheduler.jobs.every((j) => j.telegramAccountId == '+111'),
          isTrue);
      await settle();

      // A restart must not hand them to the next account that signs in.
      final relaunched = UploadScheduler();
      await relaunched.load();
      expect(relaunched.todayTelegramCountForAccount('+111'), 2);
      expect(relaunched.todayTelegramCountForAccount('+222'), 0);

      // And an account that already knows its uploads is never re-stamped.
      relaunched.attributeLegacyTelegramJobs('+222');
      expect(relaunched.todayTelegramCountForAccount('+111'), 2);
    });

    test('jobs queued before either id was recorded still count for '
        'whoever is signed in', () async {
      final job = UploadJob(
        id: 'legacy',
        assetId: 'asset',
        title: 'Legacy title',
        status: JobStatus.completed,
        completedAt: DateTime.now(),
        destination: UploadDestination.telegram,
      );
      vault['upload_queue'] = jsonEncode([job.toJson()]);

      final scheduler = UploadScheduler();
      await scheduler.load();

      expect(scheduler.completedCountForAccount('anyone@example.com'), 1);
      expect(scheduler.todayTelegramCountForAccount('+111'), 1);
      expect(scheduler.todayYoutubeCountForChannel('channel-a'), 0);
    });
  });

  group('storage safety', () {
    test('a failed storage read never lets a save erase the stored queue',
        () async {
      final stored = jsonEncode({
        'jobs': [
          UploadJob(
            id: 'kept',
            assetId: 'asset',
            title: 'Kept',
            status: JobStatus.completed,
            destination: UploadDestination.telegram,
          ).toJson(),
        ],
        'deletedTelegram': <String>[],
        'deletedYoutube': <String>[],
        'paused': false,
      });
      vault['upload_queue'] = stored;
      FlutterSecureStoragePlatform.instance = _FailingReadStorage(vault);

      final scheduler = UploadScheduler();
      await scheduler.load();
      expect(scheduler.jobs, isEmpty);
      expect(scheduler.writesBlocked, isTrue);

      await scheduler.addJobs(
        [{'assetId': 'new', 'title': 'New'}],
        'channel',
        'someone@example.com',
        destination: UploadDestination.telegram,
      );
      await scheduler.setPaused(true);
      await settle();

      expect(vault['upload_queue'], stored,
          reason: 'a save must never run over a blob that was not read');
    });

    test('an unparseable queue is parked before anything writes over it',
        () async {
      const raw = '{"jobs": [ this is not json';
      vault['upload_queue'] = raw;

      final scheduler = UploadScheduler();
      await scheduler.load();
      expect(scheduler.jobs, isEmpty);

      await scheduler.setPaused(true);
      await settle();

      expect(vault['upload_queue_unreadable'], raw,
          reason: 'the original bytes must survive the first save');
      expect(vault['upload_queue'], isNot(raw));
    });

    test('a fresh install with nothing stored can still save', () async {
      final scheduler = UploadScheduler();
      await scheduler.load();
      expect(scheduler.writesBlocked, isFalse);

      await scheduler.setPaused(true);
      await settle();

      expect((await _readJobs(vault))?['paused'], isTrue);
    });

    test('every save also lands in the mirror, and a keychain that has gone '
        'away is covered by it', () async {
      await schedulerWith(['a', 'b']);
      await settle();

      final prefs = await SharedPreferences.getInstance();
      final mirror = prefs.getString('upload_queue_mirror');
      expect(mirror, isNotNull,
          reason: 'the mirror is the copy that survives a broken keychain');
      expect(_decodeQueue(mirror!)['jobs'], hasLength(2));

      // The entitlement/signing of the build changed and the keychain no
      // longer answers at all: the queue must still come back from the
      // mirror, and must not be locked into read-only mode.
      FlutterSecureStoragePlatform.instance = _FailingReadStorage(vault);

      final reloaded = UploadScheduler();
      await reloaded.load();
      expect(reloaded.writesBlocked, isFalse,
          reason: 'a mirror copy is a successful read, not a failure');
      expect(reloaded.jobs.map((j) => j.title), containsAll(['a', 'b']));

      // And it can keep saving: with the keychain refusing writes, the new
      // state still reaches the mirror, which is where the next read looks.
      await reloaded.setPaused(true);
      await settle();
      expect(
          _decodeQueue(prefs.getString('upload_queue_mirror')!)['paused'], isTrue);
    });

    test('the newer of the two stores wins when they disagree', () async {
      const older = '2024-01-01T00:00:00.000000';
      const newer = '2025-06-01T00:00:00.000000';
      final prefs = await SharedPreferences.getInstance();

      Future<void> expectWinner({required String winner}) async {
        final scheduler = UploadScheduler();
        await scheduler.load();
        expect(scheduler.writesBlocked, isFalse);
        expect(scheduler.jobs.map((j) => j.title), [winner],
            reason: 'the copy with the later savedAt must be used, '
                'whichever store it lives in');
      }

      // Mirror ahead: a save written while the keychain refused to take it.
      vault['upload_queue'] = _queueBlob('Secure', savedAt: older);
      prefs.setString('upload_queue_mirror', _queueBlob('Mirror', savedAt: newer));
      await expectWinner(winner: 'Mirror');

      // Secure ahead: the mirror is a stale survivor of an earlier save.
      vault['upload_queue'] = _queueBlob('Secure', savedAt: newer);
      prefs.setString('upload_queue_mirror', _queueBlob('Mirror', savedAt: older));
      await expectWinner(winner: 'Secure');
    });
  });

  group('job file identity', () {
    test('the file name is stored on its own, never as a path', () {
      final job = UploadJob(
        id: 'job',
        assetId: 'asset',
        title: 'Title',
        fileName: 'IMG_0001.MP4',
      );

      expect(job.sourceFileName, 'IMG_0001.MP4');
      expect(job.filePath, isNull,
          reason: 'resolving a path is what exports a copy into tmp');
      final round = UploadJob.fromJson(job.toJson());
      expect(round.fileName, 'IMG_0001.MP4');
      expect(round.sourceFileName, 'IMG_0001.MP4');
    });

    test('a legacy job that only carries a path still answers with its name',
        () {
      final legacy = UploadJob(
        id: 'job',
        assetId: 'asset',
        title: 'Title',
        filePath: '/var/mobile/tmp/.video/clip.mp4',
      );

      expect(legacy.sourceFileName, 'clip.mp4');
      expect(UploadJob.fromJson(legacy.toJson()).sourceFileName, 'clip.mp4');
    });

    test('a job with neither answers with nothing rather than a path', () {
      final job = UploadJob(id: 'job', assetId: 'asset', title: 'Title');
      expect(job.sourceFileName, isNull);
    });
  });

  test('a job whose exported copy was freed by iOS runs again on load',
      () async {
    vault['upload_queue'] = jsonEncode({
      'jobs': [
        UploadJob(
          id: 'purged',
          assetId: 'purged',
          title: 'Purged',
          status: JobStatus.failed,
          error: 'PathNotFoundException: Cannot open file, path = '
              '/var/mobile/.../tmp/.video/clip.mp4 (OS Error: No such file '
              'or directory, errno = 2)',
          destination: UploadDestination.telegram,
        ).toJson(),
        UploadJob(
          id: 'genuine',
          assetId: 'genuine',
          title: 'Genuine',
          status: JobStatus.failed,
          error: 'Not signed in',
          destination: UploadDestination.telegram,
        ).toJson(),
      ],
      'deletedTelegram': <String>[],
      'deletedYoutube': <String>[],
      // Paused so the re-queued job is not claimed before it is asserted on.
      'paused': true,
    });

    final scheduler = UploadScheduler();
    await scheduler.load();

    final purged = scheduler.jobs.singleWhere((j) => j.id == 'purged');
    expect(purged.status, JobStatus.pending,
        reason: 'the gallery asset still exists — a fresh export makes it '
            'runnable, so it should not be left for the user to re-tap');
    expect(purged.error, isNull);

    final genuine = scheduler.jobs.singleWhere((j) => j.id == 'genuine');
    expect(genuine.status, JobStatus.failed,
        reason: 'a real failure must not be retried behind the user\'s back');
    expect(genuine.error, 'Not signed in');
  });

  test('a missing file earns exactly one automatic pass, not one per launch',
      () async {
    // The storage-pressure failure the queue actually writes now: the copy
    // iOS freed, recorded as a readable sentence rather than an exception
    // dump. It has to be requeued the same way PathNotFoundException is, or
    // a purge would leave every row needing a manual tap.
    const missing = UploadScheduler.missingFileError;
    vault['upload_queue'] = jsonEncode({
      'jobs': [
        UploadJob(
          id: 'first',
          assetId: 'first',
          title: 'First',
          status: JobStatus.failed,
          error: missing,
          destination: UploadDestination.telegram,
        ).toJson(),
        UploadJob(
          id: 'second',
          assetId: 'second',
          title: 'Second',
          status: JobStatus.failed,
          error: missing,
          // Already had its pass. The gallery copy really is gone, so
          // bouncing it back to pending on every single launch would loop
          // it forever instead of leaving it for the user's Retry.
          autoRequeued: true,
          destination: UploadDestination.telegram,
        ).toJson(),
        UploadJob(
          id: 'other',
          assetId: 'other',
          title: 'Other',
          status: JobStatus.failed,
          error: 'Not signed in',
          destination: UploadDestination.telegram,
        ).toJson(),
      ],
      'deletedTelegram': <String>[],
      'deletedYoutube': <String>[],
      // Paused so a re-queued job is not claimed before it is asserted on.
      'paused': true,
    });

    final scheduler = UploadScheduler();
    await scheduler.load();

    final first = scheduler.jobs.singleWhere((j) => j.id == 'first');
    expect(first.status, JobStatus.pending);
    expect(first.error, isNull);
    expect(first.autoRequeued, isTrue,
        reason: 'the pass has to be recorded, or the next launch repeats it');

    final second = scheduler.jobs.singleWhere((j) => j.id == 'second');
    expect(second.status, JobStatus.failed,
        reason: 'its one automatic pass is spent');
    expect(second.error, missing);

    final other = scheduler.jobs.singleWhere((j) => j.id == 'other');
    expect(other.status, JobStatus.failed,
        reason: 'an unrelated failure must never be retried silently');

    // The flag has to survive the round trip — it lives in the stored blob,
    // not in memory, or the next launch would start the count over.
    expect(
      UploadJob.fromJson(first.toJson()).autoRequeued,
      isTrue,
    );
  });
}

/// The queue exactly as [_save] writes it: one job plus the `savedAt` stamp
/// [DurableStore] compares the two stores by.
String _queueBlob(String title, {required String savedAt}) => jsonEncode({
      'jobs': [
        UploadJob(
          id: title,
          assetId: title,
          title: title,
          status: JobStatus.completed,
          destination: UploadDestination.telegram,
        ).toJson(),
      ],
      'deletedTelegram': <String>[],
      'deletedYoutube': <String>[],
      'paused': false,
      'savedAt': savedAt,
    });

Map<String, dynamic> _decodeQueue(String raw) =>
    (jsonDecode(raw) as Map).cast<String, dynamic>();

/// A vault whose reads throw — the way an unreadable keychain does.
class _FailingReadStorage extends TestFlutterSecureStoragePlatform {
  _FailingReadStorage(super.data);

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async =>
      throw StateError('keychain unavailable');
}

Future<Map<String, dynamic>?> _readJobs(Map<String, String> vault) async {
  final raw = vault['upload_queue'];
  if (raw == null) return null;
  return (jsonDecode(raw) as Map).cast<String, dynamic>();
}

String _encodeJobs(Map<String, dynamic> data) => jsonEncode(data);
