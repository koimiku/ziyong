import 'dart:async';

import 'rule_engine.dart';
import 'site_client.dart';

/// Resolve one episode page without opening a browser or requesting video data.
class NextEpisode {
  SiteClient? _request;
  Episode? _episode;
  ResolvedMedia? _media;
  final _age = Stopwatch();
  bool get scheduled => _episode != null;

  Future<void> prepare(
    SiteClient client,
    SourceRule rule,
    Episode episode,
  ) async {
    if (scheduled || isMediaUrl(episode.url)) return;
    _episode = episode;
    final http = _request = client.fork();
    try {
      final media = await RuleEngine(http.request).resolve(rule, episode.url);
      if (!identical(http, _request)) return;
      _media = media;
      _age
        ..reset()
        ..start();
    } catch (_) {
      // Playback will perform the normal lookup, including any verification.
    } finally {
      http.close();
      if (identical(http, _request)) _request = null;
    }
  }

  ResolvedMedia? take([Episode? episode]) {
    final fresh =
        identical(episode, _episode) &&
        _age.elapsed < const Duration(minutes: 1);
    final result = fresh ? _media : null;
    _request?.close();
    _request = null;
    _episode = null;
    _media = null;
    return result;
  }
}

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
