import 'dart:async';

import 'rule_engine.dart';

/// Give cheap HTML extraction a head start. Only a playable result wins.
class MediaResolver {
  MediaResolver({
    this.headStart = const Duration(milliseconds: 1500),
    this.deadline = const Duration(seconds: 22),
  });

  final Duration headStart, deadline;
  final _result = Completer<ResolvedMedia?>();
  void cancel() {
    if (!_result.isCompleted) _result.complete(null);
  }

  Future<ResolvedMedia?> resolve({
    required Future<ResolvedMedia?> Function() direct,
    required Future<ResolvedMedia?> Function() browser,
  }) async {
    var browserStarted = false;
    var finished = 0;
    Object? failure;
    Future<void> attempt(Future<ResolvedMedia?> Function() run) async {
      try {
        final media = await run();
        if (media != null && !_result.isCompleted) _result.complete(media);
      } on SiteVerification catch (challenge) {
        if (!_result.isCompleted) _result.completeError(challenge);
      } catch (error) {
        failure ??= error;
      }
      if (++finished == 2 && !_result.isCompleted) {
        if (failure != null) {
          _result.completeError(failure!);
        } else {
          _result.complete(null);
        }
      }
    }

    void startBrowser() {
      if (browserStarted || _result.isCompleted) return;
      browserStarted = true;
      unawaited(attempt(browser));
    }

    final timer = Timer(headStart, startBrowser);
    unawaited(attempt(direct).then((_) => startBrowser()));
    try {
      return await _result.future.timeout(
        deadline,
        onTimeout: () {
          throw TimeoutException('解析超时，请重试或切换线路');
        },
      );
    } finally {
      timer.cancel();
      cancel();
    }
  }
}
