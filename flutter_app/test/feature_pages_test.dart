import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:anime_flutter/app_controller.dart';
import 'package:anime_flutter/data/library_store.dart';
import 'package:anime_flutter/domain/library_backup.dart';
import 'package:anime_flutter/features/startup.dart';
import 'package:anime_flutter/features/source_page.dart';
import 'package:anime_flutter/features/history_page.dart';
import 'package:anime_flutter/data/tokusatsu.dart';
import 'package:anime_flutter/rules/rule_engine.dart';
import 'package:anime_flutter/rules/site_client.dart';

class _SearchClient extends Fake implements SiteClient {
  final requests = <Completer<String>>[];
  final urls = <String>[];
  @override
  Future<String> request(PreparedRequest request) {
    final result = Completer<String>();
    requests.add(result);
    urls.add(request.url);
    return result.future;
  }

  final children = <_SearchClient>[];
  bool closed = false;
  @override
  SiteClient fork() {
    final child = _SearchClient();
    children.add(child);
    return child;
  }

  @override
  void close() => closed = true;
}

JsonMap _rule(String name, {String? label}) => {
  'name': name,
  'displayName': ?label,
  'baseUrl': 'https://example.com/',
  'searchURL': '/$name?q=@keyword',
  'searchList': '//li',
  'searchName': '//a',
  'searchResult': '//a',
  'chapterRoads': '//ul',
  'chapterResult': '//li/a',
};

void main() {
  sqfliteFfiInit();
  late LibraryStore store;
  late AppController controller;
  setUp(() async {
    store = await LibraryStore.open(
      factory: databaseFactoryFfiNoIsolate,
      path: inMemoryDatabasePath,
    );
    controller = AppController(store, await store.read());
  });
  tearDown(() async {
    controller.dispose();
    await store.close();
  });
  testWidgets('remembered match skips lookup and manual search refreshes it', (
    tester,
  ) async {
    final client = _SearchClient();
    controller.library = LibraryBackup(
      history: const [
        {
          'id': 42,
          'progress': {
            'sourceName': 'saved',
            'sourceBase': 'https://example.com/',
            'sourceTitle': '已确认的剧集',
            'sourceUrl': '/saved-title',
          },
        },
      ],
      rules: [_rule('saved')],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SourcePage(
          subject: const Subject({'id': 42, 'name': '找到的剧集'}),
          controller: controller,
          createClient: () => client,
        ),
      ),
    );
    expect(find.text('上次播放'), findsOneWidget);
    expect(find.text('已确认的剧集'), findsOneWidget);
    expect(client.requests, isEmpty);
    await tester.tap(find.byTooltip('搜索'));
    await tester.pump();
    expect(client.requests, hasLength(1));
    expect(find.text('已确认的剧集'), findsNothing);
    client.requests.single.complete('<li><a href="/fresh">找到的剧集</a></li>');
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ListTile, '找到的剧集'), findsOneWidget);
  });
  testWidgets(
    'playback failures rank behind untested sites even for the last source',
    (tester) async {
      final client = _SearchClient();
      final rules = [
        for (final name in ['bad', 'untested', 'slow', 'fast']) _rule(name),
      ];
      controller.library = LibraryBackup(
        history: const [
          {
            'id': 42,
            'progress': {'sourceName': 'bad'},
          },
        ],
        rules: rules,
      );
      controller.playbackStats
        ..record(SourceRule(rules[0]), '1')
        ..record(SourceRule(rules[2]), '1', startupMs: 3000)
        ..record(SourceRule(rules[3]), '1', startupMs: 500);
      await tester.pumpWidget(
        MaterialApp(
          home: SourcePage(
            subject: const Subject({'id': 42, 'name': '剧集'}),
            controller: controller,
            createClient: () => client,
          ),
        ),
      );
      expect(client.urls.map((url) => Uri.parse(url).path), [
        '/fast',
        '/slow',
        '/untested',
      ]);
      for (final request in client.requests.reversed.toList()) {
        request.complete('<li><a href="/result">剧集</a></li>');
      }
      await tester.pump();
      expect(Uri.parse(client.urls.last).path, '/bad');
      client.requests.last.complete('');
      await tester.pumpAndSettle();
      final rows = tester.widgetList<ListTile>(find.byType(ListTile));
      expect(rows, isNotEmpty);
      expect(
        tester.getTopLeft(find.text('fast').last).dy,
        lessThan(tester.getTopLeft(find.text('slow').last).dy),
      );
    },
  );
  testWidgets('queued searches wait for the foreground and the source route', (
    tester,
  ) async {
    final client = _SearchClient();
    controller.library = LibraryBackup(
      history: const [
        {
          'id': 42,
          'progress': {'sourceName': 'source6'},
        },
      ],
      rules: [for (var i = 0; i < 7; i++) _rule('source$i')],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SourcePage(
          subject: const Subject({'id': 42, 'name': '找到的剧集'}),
          controller: controller,
          createClient: () => client,
        ),
      ),
    );
    await tester.pump();
    expect(client.requests, hasLength(3));
    expect(Uri.parse(client.urls.first).path, '/source6');
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    unawaited(
      navigator.push<void>(MaterialPageRoute(builder: (_) => const Scaffold())),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    for (final request in client.requests) {
      request.complete('<li><a href="/found">找到的剧集</a></li>');
    }
    await tester.pump();
    expect(client.requests, hasLength(3));
    navigator.pop();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(client.requests, hasLength(6));
    expect(find.widgetWithText(ListTile, '找到的剧集'), findsWidgets);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    for (final request in client.requests.skip(3)) {
      request.complete('');
    }
    await tester.pump();
    expect(client.requests, hasLength(6));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(client.requests, hasLength(7));
    client.requests.last.complete('');
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('manual selection bypasses slow searches with one extra slot', (
    tester,
  ) async {
    final client = _SearchClient();
    controller.library = LibraryBackup(
      rules: [
        for (final name in ['A', 'B', 'C', 'D', 'E', 'F']) _rule(name),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SourcePage(
          subject: const Subject({'id': 42, 'name': '星海'}),
          controller: controller,
          createClient: () => client,
        ),
      ),
    );
    Future<void> select(String name) async {
      await tester.tap(find.widgetWithText(Tab, name));
      await tester.pump();
    }

    expect(client.requests, hasLength(3));
    await select('D');
    expect(Uri.parse(client.urls.last).path, '/D');
    await select('E');
    await select('F');
    expect(client.requests, hasLength(4));
    client.requests.last.complete('');
    await tester.pump();
    expect(Uri.parse(client.urls.last).path, '/F');
    client.requests.last.complete('<li><a href="/match">星海</a></li>');
    await tester.pump();
    expect(find.widgetWithText(ListTile, '星海'), findsOneWidget);
    expect(client.requests, hasLength(5));
    for (final request in client.requests.take(3)) {
      request.complete('');
    }
    await tester.pump();
    expect(Uri.parse(client.urls.last).path, '/E');
    expect(client.urls.toSet(), hasLength(6));
    client.requests.last.complete('');
    await tester.pumpAndSettle();
    await select('全部');
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(client.requests, hasLength(6));
  });

  testWidgets(
    'a second source cancels slow chapters and ignores stale errors',
    (tester) async {
      final client = _SearchClient();
      controller.library = LibraryBackup(rules: [_rule('source')]);
      await tester.pumpWidget(
        MaterialApp(
          home: SourcePage(
            subject: const Subject({
              'id': 42,
              'name_cn': '慢片源',
              'name': '其他片源',
            }),
            controller: controller,
            createClient: () => client,
          ),
        ),
      );
      client.requests.single.complete(
        '<li><a href="/slow">慢片源</a></li><li><a href="/other">其他片源</a></li>',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '慢片源'));
      await tester.pump();
      await tester.tap(find.text('其他片源'));
      await tester.pump();
      expect(client.children, hasLength(2));
      expect(client.children.first.closed, isTrue);
      expect(client.children.last.closed, isFalse);
      expect(client.closed, isFalse);
      client.children.first.requests.single.completeError(Exception('旧请求'));
      await tester.pump();
      expect(find.textContaining('旧请求'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      client.children.last.requests.single.completeError(Exception('当前请求'));
      await tester.pump();
      expect(find.textContaining('当前请求'), findsOneWidget);
      expect(client.children.last.closed, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'source tabs reuse matches, cancel hidden chapters and retry one failure',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 580));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final client = _SearchClient();
      controller.library = LibraryBackup(
        rules: [
          for (final name in ['甲', '乙', '丙'])
            _rule('source${name.codeUnitAt(0)}', label: name),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: SourcePage(
            subject: const Subject({
              'id': 42,
              'name_cn': '结果一',
              'name': '结果二',
              'aliases': ['结果三'],
            }),
            controller: controller,
            createClient: () => client,
          ),
        ),
      );
      client.requests[0].complete('<li><a href="/1">结果一</a></li>');
      client.requests[1].complete('<li><a href="/2">结果二</a></li>');
      client.requests[2].completeError(Exception('offline'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ListTile, '结果一'));
      await tester.pump();
      await tester.tap(find.widgetWithText(Tab, '乙'));
      await tester.pumpAndSettle();
      expect(client.children.single.closed, isTrue);
      expect(find.widgetWithText(ListTile, '结果一'), findsNothing);
      expect(find.text('结果二'), findsOneWidget);
      expect(client.requests, hasLength(3));
      await tester.tap(find.widgetWithText(Tab, '全部'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('重试'));
      await tester.tap(find.text('重试'));
      await tester.pump();
      expect(client.requests, hasLength(4));
      client.requests.last.complete('<li><a href="/3">结果三</a></li>');
      await tester.pumpAndSettle();
      expect(find.text('3 个片源 · 3 个结果'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'source picker hides suggestions, reveals them on demand and resets on a new search',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 580));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final clients = <_SearchClient>[];
      controller.library = LibraryBackup(
        rules: [_rule('sourceA'), _rule('sourceB')],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: SourcePage(
            subject: const Subject({
              'id': 42,
              'name_cn': '星海 第二季',
              'name': 'Star Sea S2',
            }),
            controller: controller,
            createClient: () {
              clients.add(_SearchClient());
              return clients.last;
            },
          ),
        ),
      );
      final initial = clients.single;
      initial.requests[0].complete(
        '<li><a href="/movie">星海 剧场版</a></li><li><a href="/match">Star Sea Season 2</a></li>',
      );
      initial.requests[1].complete('<li><a href="/unrelated">海边的日记</a></li>');
      await tester.pumpAndSettle();
      expect(find.text('1 个片源 · 1 个结果'), findsOneWidget);
      expect(find.text('Star Sea Season 2'), findsOneWidget);
      expect(find.text('星海 剧场版'), findsNothing);
      expect(find.text('海边的日记'), findsNothing);
      await tester.tap(find.text('查看全部结果'));
      await tester.pumpAndSettle();
      expect(find.text('2 个片源 · 3 个结果'), findsOneWidget);
      expect(find.text('星海 剧场版'), findsOneWidget);
      await tester.tap(find.widgetWithText(Tab, 'sourceB'));
      await tester.pumpAndSettle();
      expect(find.text('没有找到匹配的剧集'), findsOneWidget);
      expect(find.text('海边的日记'), findsNothing);
      await tester.tap(find.text('查看全部结果'));
      await tester.pumpAndSettle();
      expect(find.text('海边的日记'), findsOneWidget);
      expect(initial.requests, hasLength(2));
      await tester.enterText(find.byType(TextField), '海边的日记');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pump();
      clients.last.requests.single.complete(
        '<li><a href="/old">Star Sea S2</a></li><li><a href="/new">海边的日记</a></li>',
      );
      await tester.pumpAndSettle();
      expect(find.text('Star Sea S2'), findsNothing);
      expect(find.widgetWithText(ListTile, '海边的日记'), findsOneWidget);
      expect(find.text('只看匹配'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('long histories use a lazy builder', (tester) async {
    controller.library = LibraryBackup(
      history: [
        for (var i = 0; i < 5000; i++) {'id': i, 'name': '历史$i'},
      ],
    );
    await tester.pumpWidget(
      MaterialApp(home: HistoryPage(controller: controller)),
    );
    expect(
      tester.widget<ListView>(find.byType(ListView)).childrenDelegate,
      isA<SliverChildBuilderDelegate>(),
    );
    expect(find.text('历史0'), findsOneWidget);
    expect(find.text('历史4999'), findsNothing);
  });

  testWidgets(
    'disabled startup opens immediately and malformed images cannot block launch',
    (tester) async {
      await controller.setSetting(
        'anime-startup',
        jsonEncode({'enabled': true, 'image': 'data:image/png;base64,????'}),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: StartupGate(
            controller: controller,
            child: const Scaffold(body: Text('首页内容')),
          ),
        ),
      );
      expect(find.text('首页内容'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('enabled startup can be skipped without waiting for its timer', (
    tester,
  ) async {
    await controller.setSetting(
      'anime-startup',
      jsonEncode({'enabled': true, 'image': ''}),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: StartupGate(
          controller: controller,
          child: const Scaffold(body: Text('首页内容')),
        ),
      ),
    );
    expect(find.text('首页内容'), findsNothing);
    await tester.tap(find.text('跳过'));
    await tester.pump();
    expect(find.text('首页内容'), findsOneWidget);
  });
  for (final width in [320.0, 393.0, 1280.0]) {
    testWidgets('rule management and editor remain usable at width $width', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 852);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(home: RuleLibraryPage(controller: controller)),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip('添加规则'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('新建规则'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('校验与格式化'));
      await tester.pumpAndSettle();
      expect(find.text('校验通过'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(controller.library.rules.single['name'], 'my-rule');
    });
  }
  testWidgets('history deletion persists and refreshes its list', (
    tester,
  ) async {
    await controller.recordProgress(const Subject({'id': 42, 'name': '测试番剧'}), {
      'episodeNumber': '第1集',
      'position': 85,
    });
    await tester.pumpWidget(
      MaterialApp(home: HistoryPage(controller: controller)),
    );
    expect(find.text('测试番剧'), findsOneWidget);
    await tester.tap(find.byTooltip('删除记录'));
    await tester.pumpAndSettle();
    expect(find.text('看过的番剧会出现在这里'), findsOneWidget);
    expect((await store.read()).history, isEmpty);
  });
  test('Tokusatsu cards preserve their partition and deduplicate cover/title links', () {
    final rows = parseTokusatsu(
      '<div class="item"><a href="/watch/example.html" title="Example"><img src="/poster.jpg"></a><a href="/watch/example.html">Example</a></div>',
    );
    expect(rows, hasLength(1));
    expect(rows.single.id, 'tz:example');
    expect(rows.single.cover, 'https://tokuzilla.net/poster.jpg');
    expect(rows.single.data['partition'], 'tokusatsu');
  });
}
