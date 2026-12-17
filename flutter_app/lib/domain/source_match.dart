import '../rules/rule_engine.dart';
import 'library_backup.dart';

/// Only title fields are aliases. The infobox also contains staff, tags, etc.
Iterable<String> sourceAliases(Subject subject) {
  final names = <String>{};
  void add(Object? value) {
    if (value is String && value.trim().isNotEmpty) {
      names.add(value.trim());
    } else if (value is List) {
      value.forEach(add);
    } else if (value is Map) {
      add(value['v'] ?? value['value'] ?? value['name']);
    }
  }

  for (final field in [
    'name_cn',
    'title_cn',
    'name',
    'title',
    'aliases',
    'title_synonyms',
  ]) {
    add(subject.data[field]);
  }
  final info = subject.data['infobox'];
  if (info is List) {
    for (final row in info.whereType<Map>()) {
      if (const {'别名', '別名', '原名', '英文名', '中文名'}.contains(row['key'])) {
        add(row['value']);
      }
    }
  }
  names.remove(subject.title.trim());
  return names;
}

typedef _Title = ({String base, int? season, String edition});

final _fullWidth = RegExp(r'[！-～]');
final _separators = RegExp(
  r'[\s\u200b:：・·，,、。.!?！？“”‘’「」『』《》【】()\[\]~～／/_\-—–]+',
);
final _decoration = RegExp(
  r'(?:日语|日語|国语|國語|普通话|粤语|粵語|中文配音|简体中文|中文字幕|简中|繁中|双语字幕|高清|超清|完结|全集|更新至第?\d+集|全\d+集|1080p|720p|2160p|4k|tv)(?:版)?$',
);
final _season = RegExp(
  r'第?([一二三四五六七八九十两\d]{1,3})(?:季|期|部)|(?:season|s)0?(\d{1,2})(?!\d)|(\d{1,2})(?:st|nd|rd|th)season',
);
final _edition = RegExp(
  r'剧场版|劇場版|电影版|電影版|the\s*movie|(?<![a-z])(?:ova|oad)(?![a-z])|特别篇|特別篇|总集篇|總集篇|外传|外傳',
);

int? _seasonNumber(String number) {
  final digits = int.tryParse(number);
  if (digits != null) return digits;
  const numerals = '零一二三四五六七八九';
  final parts = number.replaceAll('两', '二').split('十');
  if (parts.length > 2 ||
      parts.any((s) => s.length > 1 || !numerals.contains(s))) {
    return null;
  }
  if (parts.length == 1) return numerals.indexOf(parts.first);
  final tens = parts.first.isEmpty ? 1 : numerals.indexOf(parts.first);
  return tens * 10 + numerals.indexOf(parts.last);
}

_Title _parseTitle(String value) {
  final folded = value
      .replaceAllMapped(
        _fullWidth,
        (m) => String.fromCharCode(m[0]!.codeUnitAt(0) - 0xfee0),
      )
      .toLowerCase();
  // Detect formats before removing spaces, so e.g. "Road" is not an OAD.
  final marker = _edition.firstMatch(folded)?[0];
  final edition = switch (marker) {
    null => '',
    '特別篇' => '特别篇',
    '總集篇' => '总集篇',
    '外傳' => '外传',
    '特别篇' || '总集篇' || '外传' || 'ova' || 'oad' => marker,
    _ => 'movie',
  };
  var base = (marker == null ? folded : folded.replaceFirst(marker, ''))
      .replaceAll(_separators, '');
  // Strip known release labels only, never arbitrary bracketed subtitles.
  for (var i = 0; i < 4; i++) {
    final shorter = base.replaceFirst(_decoration, '');
    if (shorter.isEmpty || shorter == base) break;
    base = shorter;
  }
  final seasonMatch = _season.firstMatch(base);
  int? season;
  if (seasonMatch != null) {
    season = _seasonNumber(seasonMatch[1] ?? seasonMatch[2] ?? seasonMatch[3]!);
    if (season != null) {
      base = base.replaceRange(seasonMatch.start, seasonMatch.end, '');
    }
  }
  return (base: base, season: season, edition: edition);
}

class SourceMatches {
  SourceMatches(this.matches, [this.others = const []]);
  final List<SourceHit> matches, others;
  late final _all = [...matches, ...others];
  List<SourceHit> visible(bool showAll) =>
      showAll && others.isNotEmpty ? _all : matches;
}

/// Match one selected work. A substring alone is not evidence that two
/// titles refer to the same show, especially for short names and sequels.
class SourceTitleMatcher {
  SourceTitleMatcher(String keyword, {Iterable<String> aliases = const []})
    : _keyword = keyword.trim(),
      _title = _parseTitle(keyword) {
    for (final alias in aliases) {
      final name = _parseTitle(alias);
      if (name.base.isEmpty) continue;
      if (name.season != null && name.season != (_title.season ?? 1)) continue;
      if (name.edition.isNotEmpty && name.edition != _title.edition) continue;
      _aliases.add(name.base);
    }
  }

  final String _keyword;
  final _Title _title;
  final _aliases = <String>{};

  int _rank(String text) {
    if (_keyword.isNotEmpty && text.trim() == _keyword) return 3;
    final candidate = _parseTitle(text);
    if (candidate.base.isEmpty || candidate.edition != _title.edition) return 0;
    if ((candidate.season ?? 1) != (_title.season ?? 1)) return 0;
    if (candidate.base == _title.base) return 2;
    return _aliases.contains(candidate.base) ? 1 : 0;
  }

  SourceMatches select(Iterable<SourceHit> hits, {int limit = 60}) {
    // Rank before limiting. Some sites put suggestions ahead of the actual hit.
    final groups = List.generate(4, (_) => <String, SourceHit>{});
    for (final hit in hits) {
      final group = groups[_rank(hit.name)];
      if (group.length < limit) group.putIfAbsent(hit.source, () => hit);
    }
    final seen = <String>{};
    bool unique(SourceHit hit) => seen.add(hit.source);
    final matched = groups.reversed
        .take(3)
        .expand((group) => group.values)
        .where(unique)
        .take(limit)
        .toList();
    return SourceMatches(
      matched,
      groups[0].values.where(unique).take(limit - matched.length).toList(),
    );
  }
}
