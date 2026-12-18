import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:html/parser.dart' as html;
import 'package:html/dom.dart' show Node;

import '../domain/library_backup.dart';
import 'selectors.dart';

const ruleUserAgent =
    'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36';
typedef RuleRequest = Future<String> Function(PreparedRequest request);

class PreparedRequest {
  const PreparedRequest(
    this.url, {
    this.method = 'GET',
    this.headers = const {},
    this.body,
  });
  final String url, method;
  final Map<String, String> headers;
  final String? body;
}

class SiteVerification implements Exception {
  const SiteVerification(this.rule, this.url);
  final SourceRule rule;
  final String url;
  @override
  String toString() => '该片源需要先完成网站验证';
}

class SourceRule {
  SourceRule(JsonMap raw) : data = Map.unmodifiable(raw) {
    // Reuse the strict backup boundary so rules imported alone obey the same contract.
    LibraryBackup.decode(LibraryBackup(rules: [raw]).encode());
  }
  final JsonMap data;
  String get name => text('name');
  String get label => text('displayName').isEmpty ? name : text('displayName');
  String get baseUrl =>
      text('baseUrl').isNotEmpty ? text('baseUrl') : text('baseURL');
  String text(String key) => '${data[key] ?? ''}';
  JsonMap config(String key) =>
      data[key] is Map ? Map<String, dynamic>.from(data[key]) : {};
  Map<String, String> headers(String url, {bool playback = false}) => {
    if (!playback)
      'Accept':
          'text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8',
    'User-Agent': text('userAgent').isEmpty ? ruleUserAgent : text('userAgent'),
    'Referer': text('referer').isNotEmpty
        ? text('referer')
        : playback
        ? '${Uri.parse(url).origin}/'
        : baseUrl.isNotEmpty
        ? baseUrl
        : '${Uri.parse(url).origin}/',
  };
}

class SourceHit {
  const SourceHit(this.rule, this.name, this.source);
  final SourceRule rule;
  final String name, source;
}

class Episode {
  const Episode(this.name, this.url);
  final String name, url;
}

// Only plain episode numbers are interchangeable. Keep SP, OVA and parts distinct.
final _episodeNumber = RegExp(
  r'^(?:第\s*|EP\s*)?(\d{1,4})\s*(?:集|话|話|回)?$',
  caseSensitive: false,
);

String episodeKey(String label) {
  final text = label.trim();
  final number = _episodeNumber.firstMatch(text)?[1];
  return number == null ? text : int.parse(number).toString();
}

class EpisodeLine {
  const EpisodeLine(this.name, this.episodes);
  final String name;
  final List<Episode> episodes;

  // Sources may reorder episodes or repeat labels across specials.
  int uniqueEpisodeIndex(String label) {
    final key = episodeKey(label);
    if (key.isEmpty) return -1;
    bool matches(Episode episode) => episodeKey(episode.name) == key;
    final index = episodes.indexWhere(matches);
    return index == episodes.lastIndexWhere(matches) ? index : -1;
  }
}

class ResolvedMedia {
  const ResolvedMedia(this.url, this.headers, {this.fromBrowser = false});
  final String url;
  final Map<String, String> headers;
  final bool fromBrowser;
}

String absoluteUrl(String base, String value) {
  if (value.trim().isEmpty) return '';
  final url = Uri.parse(base).resolve(value.trim());
  if (!{'http', 'https'}.contains(url.scheme)) {
    throw const FormatException('片源地址必须使用 HTTP 或 HTTPS');
  }
  return url.toString();
}

String template(String input, JsonMap variables, {bool encode = false}) =>
    input.replaceAllMapped(RegExp(r'@([A-Za-z_][A-Za-z0-9_]*)'), (match) {
      final key = match[1]!;
      if (!variables.containsKey(key)) {
        if (match.start > 0 &&
            RegExp(r'[A-Za-z0-9_]').hasMatch(input[match.start - 1])) {
          return match[0]!;
        }
        throw FormatException('缺少模板变量 @$key');
      }
      final value = '${variables[key] ?? ''}';
      return encode ? Uri.encodeComponent(value) : value;
    });
dynamic render(dynamic input, JsonMap variables) {
  if (input is String) {
    final exact = RegExp(r'^@([A-Za-z_][A-Za-z0-9_]*)$').firstMatch(input);
    if (exact != null) {
      if (!variables.containsKey(exact[1])) {
        throw FormatException('缺少模板变量 ${exact[1]}');
      }
      return variables[exact[1]];
    }
    return template(input, variables);
  }
  if (input is List) {
    return input.map((value) => render(value, variables)).toList();
  }
  if (input is Map) {
    return {
      for (final entry in input.entries)
        template('${entry.key}', variables): render(entry.value, variables),
    };
  }
  return input;
}

PreparedRequest apiRequest(SourceRule rule, JsonMap config, JsonMap variables) {
  final request = config['request'] as Map? ?? {};
  final uri = Uri.parse(
    absoluteUrl(
      rule.baseUrl,
      template('${request['url'] ?? ''}', variables, encode: true),
    ),
  );
  final query = render(request['query'] ?? {}, variables) as Map;
  final url = uri
      .replace(
        queryParameters: {
          ...uri.queryParameters,
          for (final entry in query.entries)
            if (entry.value != null) '${entry.key}': '${entry.value}',
        },
      )
      .toString();
  final customHeaders = render(request['headers'] ?? {}, variables) as Map;
  final headers = {
    ...rule.headers(url),
    for (final entry in customHeaders.entries) '${entry.key}': '${entry.value}',
  };
  final method = '${request['method'] ?? 'GET'}'.toUpperCase() == 'POST'
      ? 'POST'
      : 'GET';
  String? body;
  if (method == 'POST' && request['bodyType'] == 'json') {
    headers.putIfAbsent('Content-Type', () => 'application/json');
    body = jsonEncode(render(request['body'] ?? {}, variables));
  } else if (method == 'POST' && request['bodyType'] == 'form') {
    headers.putIfAbsent(
      'Content-Type',
      () => 'application/x-www-form-urlencoded',
    );
    final fields = render(request['body'] ?? {}, variables) as Map;
    body = Uri(
      queryParameters: {
        for (final entry in fields.entries)
          '${entry.key}': '${entry.value ?? ''}',
      },
    ).query;
  }
  return PreparedRequest(url, method: method, headers: headers, body: body);
}

class RuleEngine {
  const RuleEngine(this.request);
  final RuleRequest request;

  Future<List<JsonMap>> _rows(
    SourceRule rule,
    PreparedRequest prepared, {
    String? source,
  }) async {
    final raw = await request(prepared);
    final message = {
      'rule': rule.data,
      'raw': raw,
      'url': prepared.url,
      'kind': source == null ? 'search' : 'chapters',
      'source': ?source,
    };
    final parsed = raw.length > 8000
        ? await compute(parseRuleDocument, message)
        : parseRuleDocument(message);
    if (parsed['verify'] == true) throw SiteVerification(rule, prepared.url);
    return (parsed['rows'] as List).cast<JsonMap>();
  }

  Future<List<SourceHit>> search(SourceRule rule, String keyword) async {
    PreparedRequest prepared;
    if (rule.text('searchMode') == 'api') {
      prepared = apiRequest(rule, rule.config('searchApiConfig'), {
        'keyword': keyword,
      });
    } else {
      final uri = Uri.parse(
        absoluteUrl(
          rule.baseUrl,
          rule
              .text('searchURL')
              .replaceAll('@keyword', Uri.encodeComponent(keyword)),
        ),
      );
      prepared = rule.data['usePost'] == true
          ? PreparedRequest(
              uri.replace(query: '').toString(),
              method: 'POST',
              headers: {
                ...rule.headers(uri.toString()),
                'Content-Type': 'application/x-www-form-urlencoded',
              },
              body: uri.query,
            )
          : PreparedRequest(
              uri.toString(),
              headers: rule.headers(uri.toString()),
            );
    }
    final rows = await _rows(rule, prepared);
    return rows.map((row) => SourceHit(rule, row['name'], row['url'])).toList();
  }

  Future<List<EpisodeLine>> chapters(SourceRule rule, String source) async {
    final prepared = rule.text('chapterMode') == 'api'
        ? apiRequest(rule, rule.config('chapterApiConfig'), {'source': source})
        : PreparedRequest(
            absoluteUrl(
              rule.baseUrl,
              rule.text('detailURL').isEmpty
                  ? source
                  : template(rule.text('detailURL'), {
                      'source': source,
                    }, encode: true),
            ),
            headers: rule.headers(absoluteUrl(rule.baseUrl, source)),
          );
    final rows = await _rows(rule, prepared, source: source);
    final lines = [
      for (final row in rows)
        EpisodeLine(row['name'], [
          for (final ep in row['episodes'] as List)
            Episode(ep['name'], ep['url']),
        ]),
    ];
    if (lines.isEmpty && rule.data['singleEpisodeFallback'] == true) {
      return [
        EpisodeLine(rule.name, [
          Episode('播放', absoluteUrl(rule.baseUrl, source)),
        ]),
      ];
    }
    if (lines.isEmpty) throw const FormatException('没有解析到集数，请尝试其他片源');
    return lines;
  }

  /// Refresh signed chapter links without trusting a possibly reordered list.
  Future<String> refreshDirectUrl(
    SourceHit source,
    EpisodeLine line,
    int index,
  ) async {
    final episode = line.episodes[index];
    final original = absoluteUrl(source.rule.baseUrl, episode.url);
    if (line.uniqueEpisodeIndex(episode.name) != index) return original;
    try {
      final refreshed = await chapters(
        source.rule,
        source.source,
      ).timeout(const Duration(seconds: 4));
      final lines = refreshed.where((item) => item.name == line.name);
      if (lines.length != 1) return original;
      final fresh = lines.single;
      final match = fresh.uniqueEpisodeIndex(episode.name);
      if (match < 0) return original;
      final url = fresh.episodes[match].url;
      if (isMediaUrl(url)) return url;
    } on SiteVerification {
      rethrow;
    } catch (_) {
      // A temporary catalog failure need not prevent reconnecting to the CDN.
    }
    return original;
  }

  Future<ResolvedMedia?> resolve(SourceRule rule, String page) async {
    final url = absoluteUrl(rule.baseUrl, page);
    if (isMediaUrl(url)) {
      return ResolvedMedia(url, rule.headers(url, playback: true));
    }
    final raw = await request(PreparedRequest(url, headers: rule.headers(url)));
    final found = extractMedia(raw, page: url);
    if (rule.name == 'xgcartoon') {
      final id = RegExp(r'pframe\.xgcartoon\.com/player\.htm\?vid=([a-f0-9-]+)')
          .firstMatch(raw)?[1];
      if (id != null) {
        return ResolvedMedia(
          'https://xgct-video.bzcdn.net/$id/playlist.m3u8',
          rule.headers(url, playback: true),
        );
      }
    }
    if (found.isNotEmpty) {
      return ResolvedMedia(
        absoluteUrl(url, found),
        rule.headers(url, playback: true),
      );
    }
    if (needsVerification(rule, raw, playback: true)) {
      throw SiteVerification(rule, url);
    }
    return null;
  }
}

JsonMap parseRuleDocument(JsonMap message) {
  final rule = SourceRule(message['rule']);
  final raw = message['raw'] as String;
  final isSearch = message['kind'] == 'search';
  List<JsonMap> rows;
  try {
    if (rule.text(isSearch ? 'searchMode' : 'chapterMode') == 'api') {
      final document = jsonDecode(raw);
      final config = rule.config(
        isSearch ? 'searchApiConfig' : 'chapterApiConfig',
      );
      rows = isSearch
          ? [
              for (final node in readJsonPath(
                document,
                '${config['listPath'] ?? r'$.data[*]'}',
              ))
                if (jsonValue(
                      node,
                      '${config['namePath'] ?? r'$.name'}',
                    ).isNotEmpty &&
                    jsonValue(
                      node,
                      '${config['sourcePath'] ?? r'$.url'}',
                    ).isNotEmpty)
                  {
                    'name': jsonValue(
                      node,
                      '${config['namePath'] ?? r'$.name'}',
                    ),
                    'url': apiSearchSource(rule, config, node),
                  },
            ]
          : apiChapters(rule, document, config, '${message['source']}');
    } else {
      final root = html.parse(raw);
      if (isSearch) {
        rows = [];
        for (final node in selectXPath(
          root,
          rule.text('searchList'),
        ).whereType<Node>()) {
          final name = nodeText(
            selectXPath(node, rule.text('searchName')).firstOrNull,
          ).trim();
          final source = nodeHref(
            selectXPath(node, rule.text('searchResult')).firstOrNull,
          );
          if (name.isNotEmpty && source.isNotEmpty) {
            rows.add({'name': name, 'url': absoluteUrl(rule.baseUrl, source)});
          }
        }
      } else if (rule.text('chapterPattern').isNotEmpty) {
        final pattern = RegExp(rule.text('chapterPattern'));
        final groups = <int, Map<int, JsonMap>>{};
        for (final link in root.querySelectorAll('a[href]')) {
          final href = link.attributes['href']!;
          final match = pattern.firstMatch(href);
          if (match == null || match[1] != '${message['source']}') continue;
          final sid = int.tryParse(match[2] ?? '') ?? 0,
              nid = int.tryParse(match[3] ?? '') ?? 0;
          if (sid < 1 ||
              nid < 1 ||
              RegExp('立即播放|播放正片|在线播放').hasMatch(link.text)) {
            continue;
          }
          (groups[sid] ??= {})[nid] = {
            'name': link.text.trim().isEmpty ? '第$nid集' : link.text.trim(),
            'url': absoluteUrl(rule.baseUrl, href),
          };
        }
        rows = [
          for (final sid in groups.keys.toList()..sort())
            {
              'name': '播放线路$sid',
              'episodes': [
                for (final nid in groups[sid]!.keys.toList()..sort())
                  groups[sid]![nid],
              ],
            },
        ];
      } else {
        rows = [];
        for (final node in selectXPath(
          root,
          rule.text('chapterRoads'),
        ).whereType<Node>()) {
          final episodes = <JsonMap>[];
          // Some grids show the active episode as a button instead of a link.
          final button = rule.text('currentEpisodeButton');
          if (button.isNotEmpty) {
            final current = selectXPath(node, button).firstOrNull;
            if (current != null) {
              final canonical = root
                  .querySelector('link[rel="canonical"]')
                  ?.attributes['href'];
              final label = nodeText(current).trim();
              episodes.add({
                'name': label.isEmpty ? '当前集' : label,
                'url': absoluteUrl(rule.baseUrl, canonical ?? message['url']),
              });
            }
          }
          for (final link in selectXPath(node, rule.text('chapterResult'))) {
            final href = nodeHref(link);
            if (href.isEmpty) continue;
            final label = nodeText(link).replaceAll(RegExp(r'\s+'), '');
            episodes.add({
              'name': label.isEmpty ? '第${episodes.length + 1}集' : label,
              'url': absoluteUrl(rule.baseUrl, href),
            });
          }
          if (rule.text('episodeQueryKey').isNotEmpty) {
            final sorted = <int, JsonMap>{};
            final sourcePath = Uri.parse('${message['source']}').path;
            for (final episode in episodes) {
              final uri = Uri.parse(episode['url']);
              if (rule.data['restrictEpisodePath'] == true &&
                  uri.path != sourcePath) {
                continue;
              }
              final number = int.tryParse(
                uri.queryParameters[rule.text('episodeQueryKey')] ?? '',
              );
              if (number != null && number > 0) {
                sorted[number] = {...episode, 'name': '第$number集'};
              }
            }
            episodes
              ..clear()
              ..addAll([
                for (final number in sorted.keys.toList()..sort())
                  sorted[number]!,
              ]);
          }
          if (episodes.isNotEmpty) {
            final reverse =
                rule.data['ascendingEpisodes'] == true &&
                (int.tryParse(episodes.first['name']) ?? 0) >
                    (int.tryParse(episodes.last['name']) ?? 0);
            rows.add({
              'name': '播放线路${rows.length + 1}',
              'episodes': reverse ? episodes.reversed.toList() : episodes,
            });
          }
        }
      }
    }
  } catch (_) {
    if (needsVerification(rule, raw)) {
      return {'rows': <JsonMap>[], 'verify': true};
    }
    rethrow;
  }
  return {'rows': rows, 'verify': rows.isEmpty && needsVerification(rule, raw)};
}

String jsonValue(dynamic document, String path) =>
    readJsonPath(document, path).firstOrNull?.toString().trim() ?? '';
String apiSearchSource(SourceRule rule, JsonMap config, dynamic node) {
  final source = jsonValue(node, '${config['sourcePath'] ?? r'$.url'}');
  final format = '${config['sourceTemplate'] ?? ''}';
  return format.isEmpty
      ? source
      : absoluteUrl(
          rule.baseUrl,
          template(format, {'source': source}, encode: true),
        );
}

List<JsonMap> apiChapters(
  SourceRule rule,
  dynamic document,
  JsonMap config,
  String source,
) {
  final variables = <String, dynamic>{'source': source};
  for (final entry in (config['variables'] as Map? ?? {}).entries) {
    final value = readJsonPath(document, '${entry.value}').firstOrNull;
    if (value == null) throw FormatException('章节变量 ${entry.key} 没有匹配到值');
    variables['${entry.key}'] = value;
  }
  String episodeUrl(String raw, int road, int index) {
    final page = config['episodePage'];
    if (page is! Map || '${page['url'] ?? ''}'.isEmpty) {
      return raw.isEmpty ? '' : absoluteUrl(rule.baseUrl, raw);
    }
    final scope = {
      ...variables,
      'episodeUrl': raw,
      'roadIndex': road,
      'roadNumber': road + 1,
      'episodeIndex': index,
      'episodeNumber': index + 1,
    };
    final url = Uri.parse(
      absoluteUrl(
        rule.baseUrl,
        template('${page['url']}', scope, encode: true),
      ),
    );
    final query = render(page['query'] ?? {}, scope) as Map;
    return url
        .replace(
          queryParameters: {
            ...url.queryParameters,
            for (final entry in query.entries) '${entry.key}': '${entry.value}',
          },
        )
        .toString();
  }

  final result = <JsonMap>[];
  if (config['format'] == 'delimited') {
    final separator = '${config['roadSeparator'] ?? r'$$$'}';
    final names = jsonValue(
      document,
      '${config['roadNamesPath'] ?? r'$'}',
    ).split(separator);
    final groups = jsonValue(
      document,
      '${config['roadEpisodesPath'] ?? r'$'}',
    ).split(separator);
    for (var road = 0; road < groups.length; road++) {
      final episodes = <JsonMap>[];
      final entries = groups[road].split(
        '${config['episodeSeparator'] ?? '#'}',
      );
      for (var i = 0; i < entries.length; i++) {
        final delimiter = '${config['fieldSeparator'] ?? r'$'}';
        final offset = entries[i].indexOf(delimiter);
        if (offset < 0) continue;
        final url = episodeUrl(
          entries[i].substring(offset + delimiter.length).trim(),
          road,
          i,
        );
        if (url.isNotEmpty) {
          episodes.add({
            'name': entries[i].substring(0, offset).trim(),
            'url': url,
          });
        }
      }
      if (episodes.isNotEmpty) {
        result.add({
          'name': road < names.length && names[road].isNotEmpty
              ? names[road]
              : '播放线路${road + 1}',
          'episodes': episodes,
        });
      }
    }
  } else {
    final roads = '${config['roadsPath'] ?? ''}'.isEmpty
        ? [document]
        : readJsonPath(document, '${config['roadsPath']}');
    for (var road = 0; road < roads.length; road++) {
      final nodes = readJsonPath(
        roads[road],
        '${config['episodesPath'] ?? r'$.episodes[*]'}',
      );
      final episodes = <JsonMap>[];
      for (var i = 0; i < nodes.length; i++) {
        final raw = jsonValue(
          nodes[i],
          '${config['episodeUrlPath'] ?? r'$.url'}',
        );
        final url = episodeUrl(raw, road, i);
        if (url.isEmpty) continue;
        final name = jsonValue(
          nodes[i],
          '${config['episodeNamePath'] ?? r'$.name'}',
        );
        episodes.add({'name': name.isEmpty ? '第${i + 1}集' : name, 'url': url});
      }
      final path = '${config['roadNamePath'] ?? ''}';
      final name = path.isEmpty ? '' : jsonValue(roads[road], path);
      if (episodes.isNotEmpty) {
        result.add({
          'name': name.isEmpty ? '播放线路${road + 1}' : name,
          'episodes': episodes,
        });
      }
    }
  }
  return result;
}

final _mediaPath = RegExp(
  r'\.(m3u8|mp4|mkv|webm|m4v|mpd)$',
  caseSensitive: false,
);

String? mediaExtension(String value) {
  final uri = Uri.tryParse(value);
  if (uri == null ||
      uri.host.isEmpty ||
      !{'http', 'https'}.contains(uri.scheme)) {
    return null;
  }
  return _mediaPath.firstMatch(uri.path)?[1]?.toLowerCase();
}

bool isMediaUrl(String value) => mediaExtension(value) != null;

bool isPlaybackCandidate(String url) =>
    isMediaUrl(url) &&
    !RegExp(
      r'/(?:ads?|banner|logo|thumb)[/_.-]',
      caseSensitive: false,
    ).hasMatch(Uri.parse(url).path);

String extractMedia(String raw, {String? page}) {
  final base = page == null ? null : Uri.tryParse(page);
  String candidate(String value) {
    final link = value.trim().replaceAll('&amp;', '&');
    if (link.isEmpty) return '';
    final uri = Uri.tryParse(link);
    if (uri == null) return '';
    final url = uri.hasScheme ? link : base?.resolveUri(uri).toString() ?? '';
    return isPlaybackCandidate(url) ? url : '';
  }

  final player = RegExp(
    r'player_aaaa\s*=\s*(\{.*?\})\s*(?:;|</script>)',
    dotAll: true,
    caseSensitive: false,
  ).firstMatch(raw);
  if (player != null) {
    try {
      final data = jsonDecode(player[1]!);
      var url = '${data['url'] ?? ''}';
      final mode = int.tryParse('${data['encrypt']}') ?? 0;
      // Some players percent-encode every byte, including the scheme.
      if (mode == 1 &&
          RegExp(
            r'^(?:https?)?%[0-9a-f]{2}',
            caseSensitive: false,
          ).hasMatch(url)) {
        url = Uri.decodeComponent(url);
      } else if (mode == 1 || mode == 2) {
        url = utf8.decode(base64.decode(base64.normalize(url)));
      }
      if (mode == 2) url = Uri.decodeComponent(url);
      final resolved = candidate(url);
      if (resolved.isNotEmpty) return resolved;
    } catch (_) {
      /* Continue scanning ordinary media tags. */
    }
  }
  // A player can also contain url_next, which belongs to a different episode.
  final decoded =
      (player == null ? raw : raw.replaceRange(player.start, player.end, ' '))
          .replaceAll(r'\/', '/')
          .replaceAll(r'\u0026', '&');
  final tags = RegExp(
    r'''<(?:video|source)\b[^>]*?\s(?:data-)?src\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );
  for (final tag in tags.allMatches(decoded)) {
    final url = candidate(tag[1]!);
    if (url.isNotEmpty) return url;
  }
  final matches = RegExp(
    r'''(?:^|["'\s>])(https?://[^"'\s<>\\?#]+\.(?:m3u8|mp4|mkv|webm|m4v|mpd)(?:[?#][^"'\s<>\\]*)?)(?=["'\s<>\\]|$)''',
    caseSensitive: false,
  ).allMatches(decoded).map((match) => match[1]!);
  for (final match in matches) {
    final url = candidate(match);
    if (url.isNotEmpty) return url;
  }
  return '';
}

bool needsVerification(SourceRule rule, String raw, {bool playback = false}) {
  if (RegExp(
    r'cf-chl-|challenge-platform|cf_chl_opt|<title>\s*Just a moment|人机验证|安全检查中',
    caseSensitive: false,
  ).hasMatch(raw)) {
    return true;
  }
  // AkiAnime and DM84 embed a comment captcha below a working player.
  if (RegExp(
    r'mac_verify_img|ds-verify-img|verify[_-]submit|请输入验证码',
    caseSensitive: false,
  ).hasMatch(raw)) {
    final player = RegExp(
      r'''player_aaaa\s*=\s*\{|class=["']p_box["']\s*>\s*<iframe\s+src=''',
      caseSensitive: false,
    );
    if (!playback || !player.hasMatch(raw)) return true;
  }
  final config = rule.config('antiCrawlerConfig');
  if (config['enabled'] != true) return false;
  final detect = '${config['captchaDetectValue'] ?? ''}';
  if (detect.isEmpty) return false;
  try {
    if (config['captchaDetectType'] == 3) return RegExp(detect).hasMatch(raw);
    if (detect.startsWith('/')) {
      return selectXPath(html.parse(raw), detect).isNotEmpty;
    }
    return raw.contains(detect);
  } catch (_) {
    return false;
  }
}
