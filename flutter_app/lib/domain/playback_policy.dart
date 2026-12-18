import '../rules/rule_engine.dart';

double numeric(dynamic value) {
  final number = value is num
      ? value.toDouble()
      : double.tryParse('$value') ?? 0;
  return number.isFinite ? number : 0;
}

bool matchesPlaybackSource(Map value, SourceRule rule) {
  if (value['sourceBase'] != null && value['sourceBase'] != rule.baseUrl) {
    return false;
  }
  if (value['sourceName'] == rule.name) return true;
  final id = '${value['sourceId'] ?? ''}'.replaceFirst(RegExp('^kazumi:'), '');
  final name = '${value['sourceName'] ?? ''}'.split(' · ').first;
  return id == rule.name || name == rule.name || name == rule.label;
}

SourceHit? rememberedSource(Map? progress, SourceRule rule) {
  if (progress == null ||
      progress['sourceName'] != rule.name ||
      progress['sourceBase'] != rule.baseUrl) {
    return null;
  }
  final title = progress['sourceTitle'], url = progress['sourceUrl'];
  if (title is! String ||
      title.trim().isEmpty ||
      url is! String ||
      url.trim().isEmpty) {
    return null;
  }
  return SourceHit(rule, title, url);
}

/// Session-local observations. A transient outage should not penalize a site forever.
class PlaybackStats {
  final _recent = <(String, String, String?), ({DateTime time, int? ms})>{};

  void record(SourceRule rule, String line, {int? startupMs}) {
    final result = (time: DateTime.now(), ms: startupMs);
    _recent[(rule.name, rule.baseUrl, line)] = result;
    _recent[(rule.name, rule.baseUrl, null)] = result;
  }

  ({DateTime time, int? ms})? recent(SourceRule rule, [String? line]) {
    final result = _recent[(rule.name, rule.baseUrl, line)];
    if (result == null ||
        DateTime.now().difference(result.time) >= const Duration(minutes: 30)) {
      return null;
    }
    return result;
  }

  int priority(SourceRule rule, {String? line, bool previous = false}) {
    final result = recent(rule, line);
    const unknown = 60000;
    if (result != null && result.ms == null) return unknown + 2;
    if (previous) return -1;
    return result?.ms?.clamp(0, unknown - 1) ??
        (rule.text('searchMode') == 'api' ? unknown : unknown + 1);
  }

  ({int line, int episode})? bestLine(
    SourceRule rule,
    List<EpisodeLine> lines,
    int line,
    int episode,
    Set<int> tried,
  ) {
    final current = lines[line].episodes[episode];
    if (lines[line].uniqueEpisodeIndex(current.name) != episode) return null;
    ({int line, int episode})? best;
    int? score;
    for (var i = 0; i < lines.length; i++) {
      if (tried.contains(i)) continue;
      final rank = priority(rule, line: lines[i].name);
      if (score != null && rank >= score) continue;
      final index = lines[i].uniqueEpisodeIndex(current.name);
      if (index < 0 ||
          (i != line && lines[i].episodes[index].url == current.url)) {
        continue;
      }
      best = (line: i, episode: index);
      score = rank;
    }
    return best;
  }
}

({int line, int episode, Duration position}) resumePlayback(
  dynamic value,
  SourceHit source,
  List<EpisodeLine> lines,
) {
  const initial = (line: 0, episode: 0, position: Duration.zero);
  if (value is Map && value['fromBangumi'] == true && lines.isNotEmpty) {
    return (
      line: 0,
      episode: numeric(value['episodeNumber'])
          .toInt()
          .clamp(0, lines.first.episodes.length - 1),
      position: Duration.zero,
    );
  }
  if (value is! Map) return initial;
  if (!matchesPlaybackSource(value, source.rule)) return initial;
  final legacy = value['sourceUrl'] == null;
  if (!legacy &&
      (value['sourceName'] != source.rule.name ||
          value['sourceUrl'] != source.source)) {
    return initial;
  }
  final line = numeric(value['lineIndex']).toInt();
  if (line < 0 || line >= lines.length) return initial;
  final label = value['episodeNumber'];
  int episode;
  if (legacy) {
    final name = label ?? value['episodeLabel'] ?? value['episodeNid'] ?? 1;
    final number = int.tryParse(episodeKey('$name'));
    episode = number == null
        ? lines[line].uniqueEpisodeIndex('$name')
        : number - 1;
  } else if (label is String && label.trim().isNotEmpty) {
    episode = lines[line].uniqueEpisodeIndex(label);
  } else {
    episode = numeric(value['episodeIndex']).toInt();
  }
  if (episode < 0 || episode >= lines[line].episodes.length) return initial;
  final seconds = numeric(value['position']);
  final duration = numeric(value['duration']);
  final completed =
      numeric(value['percent']) >= 98 ||
      duration > 0 && seconds / duration >= .98;
  return (
    line: line,
    episode: episode,
    position: completed
        ? Duration.zero
        : Duration(
            seconds: seconds.clamp(0, duration > 0 ? duration : 86400).toInt(),
          ),
  );
}

Duration seekPosition(Duration value, Duration duration) => Duration(
  milliseconds: value.inMilliseconds.clamp(
    0,
    duration.inMilliseconds > 0 ? duration.inMilliseconds : 0,
  ),
);

/// A single watch session can receive pause, background and exit together.
class PlaybackProgressWriter {
  (int, int, int, int)? _last;
  Future<void>? _pending;

  Future<void> save({
    required int line,
    required int episode,
    required Duration position,
    required Duration duration,
    required Future<void> Function() persist,
  }) async {
    final checkpoint = (line, episode, position.inSeconds, duration.inSeconds);
    if (_last == checkpoint) {
      await _pending;
      return;
    }
    _last = checkpoint;
    final write = _pending = Future<void>.sync(persist);
    try {
      await write;
    } catch (_) {
      if (identical(_pending, write)) _last = null;
      rethrow;
    } finally {
      if (identical(_pending, write)) _pending = null;
    }
  }
}
