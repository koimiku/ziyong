import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:html/parser.dart';
import 'package:anime_flutter/rules/rule_engine.dart';
import 'package:anime_flutter/rules/media_resolver.dart';
import 'package:anime_flutter/rules/selectors.dart';
import 'package:anime_flutter/rules/site_client.dart';
import 'package:anime_flutter/data/tokusatsu.dart';

Map<String, dynamic> fixture() => {
  'name': 'test',
  'baseUrl': 'https://example.com/',
  'searchURL': '/search?q=@keyword',
  'searchList': '//li',
  'searchName': '//a',
  'searchResult': '//a',
  'chapterRoads': '//ul',
  'chapterResult': '//li/a',
};

void main() {
  final bundled = (jsonDecode(
    File('assets/rules.json').readAsStringSync(),
  ) as List).cast<Map<String, dynamic>>();
  SourceRule named(String name) =>
      SourceRule(bundled.singleWhere((r) => r['name'] == name));
  test('dalvdm scopes episodes to playlist containers and playback links', () async {
    final requests = <PreparedRequest>[];
    final engine = RuleEngine((req) async {
      requests.add(req);
      return requests.length == 1
          ? '{"list":[{"id":37,"name":"番剧"}]}'
          : '<div id="other-playlist" class="lists-box"><a href="/index.php/vod/play/bad">错</a></div>'
                '<div id="playlist2" class="lists-box more"><a href="/ad">广告</a><a href="/index.php/vod/play/37">第1集</a></div>';
    });
    final rule = named('dalvdm');
    final hit = (await engine.search(rule, '番剧')).single;
    final lines = await engine.chapters(rule, hit.source);
    expect(
      requests.last.url,
      'https://www.sbdl.cc/index.php/vod/detail/id/37.html',
    );
    expect(lines.single.episodes.single.name, '第1集');
  });
  test('DM84 orders descending lists from the first episode', () async {
    final engine = RuleEngine(
      (_) async => '<div id="play_list"><ul><li><a href="/p2">2</a></li><li><a href="/p1">1</a></li></ul></div>',
    );
    final line = (await engine.chapters(named('DM84'), '/v/1.html')).single;
    expect(line.episodes.map((ep) => ep.name), ['1', '2']);
    expect(line.episodes.first.url, 'https://dm84.top/p1');
  });
  test('mutefun reads the card link itself and LMM recognizes its verification page', () async {
    final engine = RuleEngine(
      (_) async => '<section class="search-results-section"><a href="/v/2" class="video-card"><span class="video-card-title">番剧</span></a></section>',
    );
    expect(
      (await engine.search(named('mutefun'), '番剧')).single.source,
      'https://www.mutedm.com/v/2',
    );
    expect(
      needsVerification(
        named('LMM'),
        '<script src="/template/jable/statics/js/verify.js"></script>',
      ),
      isTrue,
    );
  });
  test(
    'xzh includes the current button along with the other episode links',
    () async {
      final engine = RuleEngine(
        (_) async => '<link rel="canonical" href="/ep1"><div class="episode-grid"><button>第1集</button><a href="/ep2">第2集</a></div>',
      );
      final line = (await engine.chapters(named('xzh'), '/show')).single;
      expect(line.episodes.map((ep) => ep.url), [
        'https://xzhacg.com/ep1',
        'https://xzhacg.com/ep2',
      ]);
    },
  );
  test('cyfz and zakoway construct the selected episode page', () async {
    final cyfz = RuleEngine(
      (_) async =>
          r'{"data":{"vod_play_from":"A","vod_play_url":"1$one#2$two"}}',
    );
    final line = (await cyfz.chapters(named('cyfz'), '35')).single;
    expect(Uri.parse(line.episodes.last.url).path, '/vodplay/35-2-1.html');
    final zakoway = RuleEngine((_) async => '{"data":[{"sort":2}]}');
    final episode = (await zakoway.chapters(
      named('zakoway'),
      '35',
    )).single.episodes.single;
    expect(episode.url, 'https://zakoway.com/subject/35?ep=2');
  });
  test('Tokusatsu episode links are sorted, deduplicated and restricted to the selected show', () async {
    final engine = RuleEngine(
      (_) async => '<a href="/watch/show.html?ep=2#watch">2</a><a href="/watch/show.html?ep=1#watch">1</a><a href="/watch/show.html?ep=2#watch">Next</a><a href="/watch/other.html?ep=9#watch">9</a>',
    );
    final lines = await engine.chapters(
      SourceRule(tokusatsuRule),
      'https://tokuzilla.net/watch/show.html',
    );
    expect(lines.single.episodes.map((ep) => ep.name), ['第1集', '第2集']);
  });
  test(
    'repository search sourceTemplate maps API IDs into chapter URLs',
    () async {
      final rule = SourceRule({
        ...fixture(),
        'searchMode': 'api',
        'searchApiConfig': {
          'request': {'url': '/api'},
          'listPath': r'$.list[*]',
          'namePath': r'$.name',
          'sourcePath': r'$.id',
          'sourceTemplate': '/GV@source/',
        },
      });
      final hit = (await RuleEngine(
        (_) async => '{"list":[{"id":123,"name":"测试"}]}',
      ).search(rule, '测试')).single;
      expect(hit.source, 'https://example.com/GV123/');
    },
  );
  test('bundled API sources preserve detail routes, line order and episode IDs', () async {
    final rules = (jsonDecode(
      await File('assets/rules.json').readAsString(),
    ) as List).cast<Map<String, dynamic>>();
    for (final raw in rules) {
      SourceRule(raw);
    }
    final source = SourceRule(
      rules.firstWhere((rule) => rule['name'] == 'xfdm'),
    );
    var calls = 0;
    final engine = RuleEngine((request) async {
      calls++;
      if (calls == 1) return '{"list":[{"id":12,"name":"测试"}]}';
      expect(request.url, 'https://dm1.xfdm.pro/bangumi/12.html');
      return '<a href="/watch/12/2/2.html">第2集</a><a href="/watch/12/1/1.html">第1集</a><a href="/watch/13/1/1.html">其他番剧</a>';
    });
    final hit = (await engine.search(source, '测试')).single;
    final lines = await engine.chapters(source, hit.source);
    expect(lines, hasLength(2));
    expect(
      lines.first.episodes.single.url,
      'https://dm1.xfdm.pro/watch/12/1/1.html',
    );
    expect(lines.last.episodes.single.name, '第2集');
  });
  test('direct HLS input accepts only HTTP playlist paths', () {
    expect(mediaExtension('https://cdn.example/v.M3U8?k=1#t'), 'm3u8');
    expect(mediaExtension('https://cdn.example/v.m3u8.mp4'), 'mp4');
    expect(mediaExtension('https://cdn.example/v.mpd'), 'mpd');
    for (final url in [
      'https://cdn.example/?next=/v.m3u8',
      'file:///tmp/v.m3u8',
      'av://hls:https://cdn.example/v.m3u8',
      '/v.m3u8',
    ]) {
      expect(mediaExtension(url), isNull, reason: url);
    }
  });
  test(
    'parser pages containing a media query are not mistaken for media files',
    () {
      expect(
        isMediaUrl(
          'https://parser.example/?url=https://cdn.example/video.m3u8',
        ),
        false,
      );
      expect(isMediaUrl('https://cdn.example/video.m3u8?key=123'), true);
      expect(isMediaUrl('file:///private/video.mp4'), false);
      expect(
        extractMedia(
          'var player_aaaa={"url":"https://parser.example/?url=https://cdn.example/video.m3u8"};',
        ),
        '',
      );
    },
  );
  test(
    'API nested and delimited chapters retain lines and episode page variables',
    () {
      final rule = SourceRule(fixture());
      final nested = apiChapters(
        rule,
        {
          'roads': [
            {
              'name': '线路A',
              'episodes': [
                {'name': '第一集', 'url': '/v1'},
              ],
            },
          ],
        },
        {'roadsPath': r'$.roads[*]', 'roadNamePath': r'$.name'},
        '/show/1',
      );
      expect(nested.single['name'], '线路A');
      expect(nested.single['episodes'][0]['url'], 'https://example.com/v1');
      final delimited = apiChapters(
        rule,
        {'id': 7, 'names': r'A$$$B', 'items': r'1$one#2$two$$$1$three'},
        {
          'format': 'delimited',
          'roadNamesPath': r'$.names',
          'roadEpisodesPath': r'$.items',
          'variables': {'id': r'$.id'},
          'episodePage': {
            'url': '/play/@id',
            'query': {
              'road': '@roadNumber',
              'episode': '@episodeNumber',
              'url': '@episodeUrl',
            },
          },
        },
        '/show/1',
      );
      expect(delimited, hasLength(2));
      final url = Uri.parse(delimited[0]['episodes'][1]['url']);
      expect(url.path, '/play/7');
      expect(url.queryParameters, {'road': '1', 'episode': '2', 'url': 'two'});
    },
  );
  test(
    'context-relative XPath preserves child positions, attributes and text',
    () {
      final root = parse(
        '<section><div class="card"><a href="/a">A</a><a href="/b">B</a></div><div class="card"><a href="/c">C</a></div></section>',
      );
      final cards = selectXPath(root, '//div[contains(@class,"card")]');
      expect(selectXPath(root, '//div/a[1]').map(nodeText), ['A', 'C']);
      expect(selectXPath(cards.first as dynamic, '//a[2]/@href'), ['/b']);
      expect(selectXPath(root, '//a[@href="/a"]/text()').map(nodeText), ['A']);
      expect(() => selectXPath(root, '//a[invalid()]'), throwsFormatException);
    },
  );
  test('XPath source search and chapter parsing retain names, URL resolution and headers', () async {
    final requests = <PreparedRequest>[];
    final rule = SourceRule(fixture());
    final engine = RuleEngine((request) async {
      requests.add(request);
      return requests.length == 1
          ? '<li><a href="/show/1">番剧</a></li>'
          : '<ul><li><a href="/play/1">第 1 集</a></li></ul>';
    });
    final hits = await engine.search(rule, '测试 & A');
    expect(Uri.parse(requests.first.url).queryParameters['q'], '测试 & A');
    expect(hits.single.source, 'https://example.com/show/1');
    expect(requests.first.headers['Referer'], 'https://example.com/');
    final lines = await engine.chapters(rule, hits.single.source);
    expect(lines.single.episodes.single.name, '第1集');
    expect(lines.single.episodes.single.url, 'https://example.com/play/1');
  });
  test(
    'JSONPath and API request retain scalar types and encode values once',
    () {
      expect(
        readJsonPath({
          'data': [
            {'id': 1},
            {'id': 2},
          ],
        }, r'$.data[*].id'),
        [1, 2],
      );
      final request = apiRequest(
        SourceRule(fixture()),
        {
          'request': {
            'url': '/api/@source',
            'method': 'POST',
            'bodyType': 'json',
            'body': {'id': '@id', 'query': '@keyword'},
            'query': {'q': '@keyword'},
          },
        },
        {'source': 'a/b', 'id': 7, 'keyword': '番 & 剧'},
      );
      expect(Uri.parse(request.url).queryParameters['q'], '番 & 剧');
      expect(Uri.parse(request.url).pathSegments.last, 'a/b');
      expect(jsonDecode(request.body!)['id'], 7);
    },
  );
  test('direct and encrypted player URLs resolve without a persistent browser', () async {
    final rule = SourceRule(fixture());
    var calls = 0;
    final url = 'https://cdn.example.com/video.m3u8?key=1';
    final engine = RuleEngine((_) async {
      calls++;
      return 'var player_aaaa = ${jsonEncode({'encrypt': 2, 'url': base64Encode(utf8.encode(Uri.encodeComponent(url)))})};';
    });
    expect((await engine.resolve(rule, url))!.url, url);
    expect(calls, 0);
    expect((await engine.resolve(rule, '/play/1'))!.url, url);
    expect(calls, 1);
  });
  test('media tags resolve against the page and take priority over unrelated clips', () {
    const page = 'https://video.example/watch/episode';
    expect(
      extractMedia(
        '"https://cdn.example/intro.mp4" <video src="../hls/current.m3u8?sig=a%2Bb&amp;exp=42"></video>',
        page: page,
      ),
      'https://video.example/hls/current.m3u8?sig=a%2Bb&exp=42',
    );
    expect(
      extractMedia('<source src="//cdn.example/movie.m4v">', page: page),
      'https://cdn.example/movie.m4v',
    );
    expect(extractMedia('<video src="/ads/promo.mp4">', page: page), isEmpty);
    expect(
      extractMedia(
        'var player_aaaa={"url":"id","url_next":"https://cdn.example/next.mp4"};',
        page: page,
      ),
      isEmpty,
    );
    expect(
      extractMedia(
        'var player_aaaa={"encrypt":1,"url":"https%3A%2F%2Fcdn.example%2Fshow.mp4"};',
      ),
      'https://cdn.example/show.mp4',
    );
    expect(extractMedia('"https://cdn.example/show.mp4.html"'), isEmpty);
    expect(
      extractMedia(
        '"https://parser.example/?url=https://cdn.example/show.mp4"',
      ),
      isEmpty,
    );
    expect(
      extractMedia(r'"https:\/\/cdn.example\/1.m3u8?k=v\u0026t=2"'),
      'https://cdn.example/1.m3u8?k=v&t=2',
    );
  });
  test('fully percent-encoded player URLs resolve without a browser', () {
    const url = 'https://cdn.example/show.m3u8?key=abc%2F123';
    final encoded = utf8
        .encode(url)
        .map((b) => '%${b.toRadixString(16)}')
        .join();
    expect(extractMedia('player_aaaa={"encrypt":1,"url":"$encoded"};'), url);
  });
  test(
    'comment forms do not block embedded players or hide real challenges',
    () async {
      final rule = SourceRule(fixture());
      const form = '<input class="ds-verify-img" placeholder="请输入验证码">';
      for (final player in [
        '<script>var player_aaaa={"url":"episode-id"};</script>',
        '<div class="p_box"><iframe src="/player"></iframe></div>',
      ]) {
        final engine = RuleEngine((_) async => '$player$form');
        expect(await engine.resolve(rule, '/show'), isNull);
        expect(needsVerification(rule, '$player$form'), isTrue);
        expect(
          needsVerification(rule, '$player$form 人机验证', playback: true),
          isTrue,
        );
      }
      final blocked = RuleEngine((_) async => form);
      await expectLater(
        blocked.resolve(rule, '/show'),
        throwsA(isA<SiteVerification>()),
      );
    },
  );
  test('a verification challenge stops automatic fallback', () async {
    final rule = SourceRule(fixture());
    var opened = false;
    await expectLater(
      MediaResolver().resolve(
        direct: () =>
            RuleEngine((_) async => 'cf-chl-platform').resolve(rule, '/show'),
        browser: () async {
          opened = true;
          return null;
        },
      ),
      throwsA(isA<SiteVerification>()),
    );
    expect(opened, isFalse);
  });
  test('reconnect refreshes only the same episode link and tolerates reordered chapters', () async {
    final source = SourceHit(SourceRule(fixture()), '番剧', '/show');
    const old = 'https://cdn.example/v.mp4?sig=expired';
    const line = EpisodeLine('播放线路1', [Episode('第2集', old)]);
    var html =
        '<ul><li><a href="/1.mp4">第1集</a></li>'
        '<li><a href="/2.mp4?sig=new">第2集</a></li></ul>';
    final engine = RuleEngine((_) async => html);
    expect(
      await engine.refreshDirectUrl(source, line, 0),
      'https://example.com/2.mp4?sig=new',
    );
    html = '<ul><li><a href="/1.mp4">第1集</a></li></ul>';
    expect(await engine.refreshDirectUrl(source, line, 0), old);
    html = 'cf-chl-platform';
    await expectLater(
      engine.refreshDirectUrl(source, line, 0),
      throwsA(isA<SiteVerification>()),
    );
  });
  test('challenge is explicit rather than an empty success', () async {
    final engine = RuleEngine(
      (_) async => '<html>Just a moment... cf-chl-platform</html>',
    );
    await expectLater(
      engine.search(SourceRule(fixture()), '番剧'),
      throwsA(isA<SiteVerification>()),
    );
  });
  test('chapter lookup and playback reuse the same HTTP connection', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final ports = <int>{};
    final sub = server.listen((req) async {
      ports.add(req.connectionInfo!.remotePort);
      req.response.write('ok');
      await req.response.close();
    });
    final owner = SiteClient();
    try {
      final origin = 'http://${server.address.address}:${server.port}';
      expect(await owner.request(PreparedRequest('$origin/chapters')), 'ok');
      final session = owner.fork();
      expect(await session.request(PreparedRequest('$origin/episode')), 'ok');
      session.close();
      await expectLater(
        session.request(PreparedRequest('$origin/closed')),
        throwsA(isA<HttpException>()),
      );
      expect(await owner.request(PreparedRequest('$origin/next')), 'ok');
      expect(ports, hasLength(1));
    } finally {
      owner.close();
      await sub.cancel();
      await server.close(force: true);
    }
  });
  test(
    'switching source cancels stalled requests but keeps the parent usable',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final origin = 'http://${server.address.address}:${server.port}';
      final owner = SiteClient();
      final arrived = <String, Completer<void>>{
        '/pending': Completer<void>(),
        '/partial': Completer<void>(),
      };
      final sub = server.listen((req) async {
        final path = req.uri.path;
        if (path == '/ok') {
          req.response.write('ok');
          await req.response.close();
          return;
        }
        if (path == '/partial') {
          req.response.write('partial');
          await req.response.flush();
        }
        arrived[path]!.complete();
      });
      try {
        for (final entry in arrived.entries) {
          final attempt = owner.fork();
          final result = expectLater(
            attempt
                .request(PreparedRequest(origin + entry.key))
                .timeout(const Duration(seconds: 3)),
            throwsA(isA<HttpException>()),
          );
          await entry.value.future;
          if (entry.key == '/partial') {
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
          attempt.close();
          await result;
          expect(await owner.request(PreparedRequest('$origin/ok')), 'ok');
        }
      } finally {
        owner.close();
        await sub.cancel();
        await server.close(force: true);
      }
    },
  );
  test('HTTP redirects carry scoped cookies and fail after close', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final origin = 'http://${server.address.address}:${server.port}';
    final listener = server.listen((request) async {
      if (request.uri.path == '/start') {
        request.response.statusCode = 302;
        request.response.cookies.add(Cookie('session', 'ok')..path = '/');
        request.response.headers.set('location', '/end');
      } else {
        request.response.write(
          request.cookies
              .map((cookie) => '${cookie.name}=${cookie.value}')
              .join(';'),
        );
      }
      await request.response.close();
    });
    final client = SiteClient();
    try {
      expect(
        await client.request(PreparedRequest('$origin/start')),
        'session=ok',
      );
      client.close();
      await expectLater(
        client.request(PreparedRequest('$origin/end')),
        throwsA(isA<HttpException>()),
      );
    } finally {
      client.close();
      await listener.cancel();
      await server.close(force: true);
    }
  });
}
