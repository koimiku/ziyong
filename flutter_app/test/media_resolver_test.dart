import 'dart:async';

import 'package:anime_flutter/rules/media_resolver.dart';
import 'package:anime_flutter/rules/rule_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const fast = ResolvedMedia('https://cdn.example/1.mp4', {});
  const web = ResolvedMedia('https://cdn.example/2.m3u8', {
    'Referer': 'https://embed.example/',
  }, fromBrowser: true);

  test('fast extraction avoids opening a browser', () async {
    var opened = false;
    final result = await MediaResolver().resolve(
      direct: () async => fast,
      browser: () async {
        opened = true;
        return web;
      },
    );
    expect(result, same(fast));
    expect(opened, isFalse);
  });

  test(
    'network errors and missing addresses both start a single fallback',
    () async {
      for (final fail in [true, false]) {
        var calls = 0;
        final result = await MediaResolver().resolve(
          direct: () async => fail ? throw TimeoutException('slow') : null,
          browser: () async {
            calls++;
            return web;
          },
        );
        expect(result, same(web));
        expect(calls, 1);
      }
    },
  );

  testWidgets('slow extraction races the browser after its head start', (
    tester,
  ) async {
    final slow = Completer<ResolvedMedia?>();
    var opened = false;
    final result = MediaResolver().resolve(
      direct: () => slow.future,
      browser: () async {
        opened = true;
        return web;
      },
    );
    await tester.pump(const Duration(milliseconds: 1499));
    expect(opened, isFalse);
    await tester.pump(const Duration(milliseconds: 1));
    expect(opened, isTrue);
    expect(await result, same(web));
    slow.completeError(Exception('late error'));
    await tester.pump();
  });

  testWidgets('an unavailable browser cannot mask a late HTTP result', (
    tester,
  ) async {
    final slow = Completer<ResolvedMedia?>();
    final result = MediaResolver().resolve(
      direct: () => slow.future,
      browser: () async => throw Exception('browser unavailable'),
    );
    await tester.pump(const Duration(seconds: 2));
    slow.complete(fast);
    expect(await result, same(fast));
  });

  testWidgets('cancelling a pending episode prevents late fallback', (
    tester,
  ) async {
    final resolver = MediaResolver();
    final slow = Completer<ResolvedMedia?>();
    var opened = false;
    final result = resolver.resolve(
      direct: () => slow.future,
      browser: () async {
        opened = true;
        return web;
      },
    );
    resolver.cancel();
    expect(await result, isNull);
    slow.complete(null);
    await tester.pump(const Duration(seconds: 30));
    expect(opened, isFalse);
  });

  testWidgets('two stalled methods time out together', (tester) async {
    final result = MediaResolver().resolve(
      direct: () => Completer<ResolvedMedia?>().future,
      browser: () => Completer<ResolvedMedia?>().future,
    );
    final check = expectLater(result, throwsA(isA<TimeoutException>()));
    await tester.pump(const Duration(seconds: 22));
    await check;
  });
}
