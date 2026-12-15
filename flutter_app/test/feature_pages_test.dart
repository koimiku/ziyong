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
      rules: [
        for (var i = 0; i < 7; i++)
          {
            'name': 'source$i',
            'baseUrl': 'https://example.com/',
            'searchURL': '/source$i?q=@keyword',
            'searchList': '//li',
            'searchName': '//a',
            'searchResult': '//a',
            'chapterRoads': '//ul',
            'chapterResult': '//li/a',
          },
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SourcePage(
          subject: const Subject({'id': 42, 'name': '测试'}),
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
    expect(find.text('找到的剧集'), findsWidgets);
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

  testWidgets(
    'a second source cancels slow chapters and ignores stale errors',
    (tester) async {
      final client = _SearchClient();
      controller.library = LibraryBackup(
        rules: const [
          {
            'name': 'source',
            'baseUrl': 'https://example.com/',
            'searchURL': '/search?q=@keyword',
            'searchList': '//li',
            'searchName': '//a',
            'searchResult': '//a',
            'chapterRoads': '//ul',
            'chapterResult': '//li/a',
          },
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: SourcePage(
            subject: const Subject({'id': 42, 'name': '测试'}),
            controller: controller,
            createClient: () => client,
          ),
        ),
      );
      client.requests.single.complete(
        '<li><a href="/slow">慢片源</a></li><li><a href="/other">其他片源</a></li>',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('慢片源'));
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
