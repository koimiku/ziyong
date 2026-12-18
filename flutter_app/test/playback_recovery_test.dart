import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:anime_flutter/domain/playback_recovery.dart';

void main() {
  late PlaybackRecovery recovery;
  late int attempts;
  late List<String> failures;
  late List<String?> notices;
  late List<Duration> interruptions;
  late bool wants;
  late bool hasMediaInfo;
  setUp(() {
    hasMediaInfo = false;
    attempts = 0;
    failures = [];
    notices = [];
    interruptions = [];
    wants = true;
    recovery = PlaybackRecovery(
      recover: () async {
        attempts++;
      },
      onFailure: failures.add,
      onNotice: notices.add,
      onInterrupted: interruptions.add,
      wantsPlayback: () => wants,
      hasMediaInfo: () => hasMediaInfo,
    );
    recovery.begin();
  });
  tearDown(() => recovery.cancel());
  testWidgets(
    'an exhausted reconnect hands the checkpoint to another line once',
    (tester) async {
      recovery.cancel();
      final switches = <Duration>[];
      recovery = PlaybackRecovery(
        recover: () async {},
        onFailure: failures.add,
        onNotice: notices.add,
        wantsPlayback: () => wants,
        onInterrupted: interruptions.add,
        onReconnectFailed: (position) {
          switches.add(position);
          if (switches.length > 1) return false;
          recovery.begin(start: position, reconnecting: true);
          return true;
        },
      );
      const checkpoint = Duration(seconds: 72);
      recovery.begin();
      recovery.progress(checkpoint);
      await tester.pump(recovery.stallTimeout);
      expect(interruptions, [checkpoint]);
      expect(switches, isEmpty);
      recovery.begin(start: checkpoint, reconnecting: true);
      recovery.networkLog('HTTP error 403');
      await tester.pump(recovery.grace);
      expect(switches, [checkpoint]);
      expect(failures, isEmpty);
      await tester.pump(recovery.stallTimeout);
      expect(failures, hasLength(1));
      await tester.pump(const Duration(minutes: 1));
      expect(switches, [checkpoint, checkpoint]);
      expect(interruptions, [checkpoint]);
    },
  );
  testWidgets(
    'a silent first open times out and an empty EOF never skips ahead',
    (tester) async {
      recovery.begin();
      recovery.progress(Duration.zero);
      await tester.pump(recovery.stallTimeout);
      expect(failures, hasLength(1));
      recovery.begin();
      expect(recovery.completed(Duration.zero), isFalse);
      await tester.pump(recovery.grace);
      expect(failures, hasLength(2));
      expect(interruptions, isEmpty);
    },
  );
  testWidgets('media metadata grants one bounded startup grace period', (
    tester,
  ) async {
    recovery.begin();
    await tester.pump(recovery.stallTimeout - const Duration(seconds: 1));
    hasMediaInfo = true;
    await tester.pump(const Duration(seconds: 1));
    expect(failures, isEmpty);
    await tester.pump(recovery.grace);
    expect(failures, hasLength(1));

    recovery.begin();
    await tester.pump(recovery.stallTimeout);
    recovery.progress(const Duration(milliseconds: 300));
    await tester.pump(recovery.grace);
    expect(failures, hasLength(1));
    await tester.pump(recovery.stallTimeout - recovery.grace);
    expect(interruptions, [const Duration(milliseconds: 300)]);
  });
  testWidgets('first progress resets the startup timeout', (tester) async {
    recovery.begin();
    await tester.pump(const Duration(seconds: 11));
    recovery.progress(const Duration(milliseconds: 200));
    await tester.pump(const Duration(seconds: 2));
    expect(failures, isEmpty);
    expect(interruptions, isEmpty);
    recovery.cancel();
  });
  testWidgets(
    'mid-stream network failure resumes the latest position once, even after a reset',
    (tester) async {
      const point = Duration(minutes: 12, milliseconds: 450);
      recovery.progress(point);
      recovery.error('HTTP 403');
      recovery.progress(Duration.zero);
      recovery.error('tcp: read failed');
      await tester.pump(const Duration(seconds: 3));
      expect(interruptions, [point]);
      expect(failures, isEmpty);
      expect(attempts, 0);
      recovery.begin(start: point, reconnecting: true);
      recovery.progress(point + const Duration(seconds: 2));
      recovery.error('tcp: read failed');
      await tester.pump(const Duration(seconds: 20));
      expect(interruptions, [point]);
      expect(failures, hasLength(1));
    },
  );
  testWidgets(
    'silent stalls are bounded, including when the reopened player never advances',
    (tester) async {
      const point = Duration(seconds: 75);
      recovery.progress(point);
      await tester.pump(const Duration(seconds: 11));
      expect(interruptions, isEmpty);
      recovery.progress(point);
      await tester.pump(const Duration(seconds: 1));
      expect(interruptions, [point]);
      recovery.begin(start: point, reconnecting: true);
      await tester.pump(const Duration(seconds: 12));
      expect(failures, hasLength(1));
      expect(interruptions, [point]);
    },
  );
  testWidgets(
    'healthy progress after reconnect allows a later independent interruption',
    (tester) async {
      recovery.begin(start: const Duration(seconds: 90), reconnecting: true);
      for (var second = 91; second <= 121; second++) {
        recovery.progress(Duration(seconds: second));
        await tester.pump(const Duration(seconds: 1));
      }
      expect(failures, isEmpty);
      recovery.progress(const Duration(seconds: 55));
      await tester.pump(const Duration(seconds: 12));
      expect(interruptions, [const Duration(seconds: 55)]);
    },
  );
  testWidgets(
    'normal completion is final but early EOF never skips the episode',
    (tester) async {
      const total = Duration(minutes: 24);
      const middle = Duration(minutes: 9);
      recovery.progress(middle);
      expect(recovery.completed(total), isFalse);
      await tester.pump(const Duration(seconds: 3));
      expect(interruptions, [middle]);
      recovery.begin(start: middle, reconnecting: true);
      recovery.progress(total - const Duration(milliseconds: 200));
      expect(recovery.completed(total), isTrue);
      await tester.pump(const Duration(minutes: 1));
      expect(interruptions, [middle]);
      expect(failures, isEmpty);
    },
  );
  testWidgets('pause, navigation and a temporary hiccup do not reconnect', (
    tester,
  ) async {
    recovery.progress(const Duration(seconds: 20));
    recovery.error('tcp: timeout');
    for (var i = 1; i <= 15; i++) {
      recovery.progress(Duration(milliseconds: 20000 + i * 30));
    }
    await tester.pump(const Duration(seconds: 4));
    expect(recovery.pending, isFalse);
    recovery.error('HTTP 500');
    wants = false;
    await tester.pump(const Duration(seconds: 15));
    wants = true;
    recovery.progress(const Duration(seconds: 40));
    recovery.cancel();
    await tester.pump(const Duration(seconds: 15));
    expect(interruptions, isEmpty);
    expect(failures, isEmpty);
  });
  testWidgets('recoverable frame errors do not interrupt advancing media', (
    tester,
  ) async {
    recovery.error('Error decoding video');
    recovery.progress(const Duration(seconds: 1));
    recovery.progress(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 4));
    expect(attempts, 0);
    expect(failures, isEmpty);
    expect(recovery.pending, false);
    recovery.cancel();
  });
  testWidgets(
    'stalled decode retries once and progress clears recovery notice',
    (tester) async {
      recovery.error('Error decoding audio');
      recovery.error('Error decoding video');
      await tester.pump(const Duration(seconds: 3));
      expect(attempts, 1);
      expect(notices.last, isNotNull);
      recovery.progress(const Duration(seconds: 1));
      recovery.progress(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 11));
      expect(failures, isEmpty);
      expect(notices.last, isNull);
      recovery.error('Error decoding video');
      await tester.pump(const Duration(seconds: 3));
      expect(attempts, 1);
      expect(failures, hasLength(1));
    },
  );
  testWidgets('unrecoverable media times out without a retry loop', (
    tester,
  ) async {
    recovery.error('codec failed');
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 11));
    expect(attempts, 1);
    expect(failures, hasLength(1));
  });
  testWidgets('denied HLS segments fail early only if playback stops', (
    tester,
  ) async {
    const denied = 'https: HTTP error 403 Forbidden';
    recovery.networkLog('Failed to create file cache');
    expect(recovery.pending, isFalse);
    recovery.networkLog(denied);
    recovery.networkLog(denied);
    await tester.pump(recovery.grace);
    expect(failures.single, contains('HTTP 403'));
    recovery.begin();
    recovery.networkLog(denied);
    recovery.progress(const Duration(seconds: 1));
    recovery.progress(const Duration(seconds: 2));
    await tester.pump(recovery.grace);
    expect(failures, hasLength(1));
    expect(interruptions, isEmpty);
    recovery.networkLog(denied);
    await tester.pump(recovery.grace);
    expect(interruptions, [const Duration(seconds: 2)]);
  });
  testWidgets('network failure does not change decoder', (tester) async {
    recovery.error('HTTP 403');
    await tester.pump(const Duration(seconds: 3));
    expect(attempts, 0);
    expect(failures, hasLength(1));
  });
  testWidgets('software mode does not attempt another decoder fallback', (
    tester,
  ) async {
    recovery.begin(software: true);
    recovery.error('decoder failed');
    await tester.pump(const Duration(seconds: 3));
    expect(attempts, 0);
    expect(failures, hasLength(1));
  });
  testWidgets('pause and navigation invalidate scheduled recovery', (
    tester,
  ) async {
    recovery.error('decoder failed');
    wants = false;
    await tester.pump(const Duration(seconds: 3));
    expect(attempts, 0);
    wants = true;
    recovery.error('decoder failed');
    recovery.cancel();
    await tester.pump(const Duration(seconds: 3));
    expect(attempts, 0);
    expect(failures, isEmpty);
  });
  testWidgets('old async recovery cannot fail a newly opened episode', (
    tester,
  ) async {
    recovery.cancel();
    final gate = Completer<void>();
    recovery = PlaybackRecovery(
      recover: () => gate.future,
      onFailure: failures.add,
      onNotice: notices.add,
      wantsPlayback: () => true,
    );
    recovery.begin();
    recovery.error('decoder failed');
    await tester.pump(const Duration(seconds: 3));
    recovery.begin();
    gate.complete();
    await tester.pump();
    await tester.pump(const Duration(seconds: 20));
    expect(failures, isEmpty);
    expect(recovery.pending, false);
  });
}
