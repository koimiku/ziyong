import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anime_flutter/data/app_update.dart';
import 'package:anime_flutter/features/update_page.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

final bytes = utf8.encode('verified installation package');
AppRelease release({
  bool android = true,
  String? url,
  String? digest,
  String tag = 'v9.0.1',
}) {
  final name = android
      ? 'app-release.apk'
      : 'anime-${tag.substring(1)}-windows-x64.zip';
  return AppRelease.fromJson({
    'tag_name': tag,
    'body': '更新说明',
    'assets': [
      {
        'name': name,
        'browser_download_url': url ?? '$releasesUrl/download/$tag/$name',
        'digest': digest ?? 'sha256:${sha256.convert(bytes)}',
        'size': bytes.length,
      },
    ],
  }, android: android);
}

class _Transfer extends Fake implements UpdateDownload {
  @override
  bool cancelled = false;
  @override
  void cancel() {
    cancelled = true;
  }

  final finish = Completer<File>();
  @override
  Future<File> run(
    AppRelease release, {
    required void Function(int) onProgress,
    Directory? directory,
    String currentVersion = appVersion,
  }) {
    onProgress(release.size ~/ 2);
    return finish.future;
  }
}

void main() {
  group('verified update downloads', () {
    late Directory folder;
    setUp(() async {
      folder = await Directory.systemTemp.createTemp('anime-updates-');
    });
    tearDown(() async {
      await folder.delete(recursive: true);
    });
    for (final android in [true, false]) {
      test(
        'validates and caches a streamed ${android ? 'APK' : 'ZIP'}',
        () async {
          var requests = 0;
          final value = release(android: android);
          MockClient makeClient() => MockClient((request) async {
            expect(request.followRedirects, isFalse);
            requests++;
            if (requests == 1) {
              expect(request.url.toString(), value.url);
              return http.Response(
                '',
                302,
                headers: {
                  'location':
                      'https://release-assets.githubusercontent.com/asset?id=1',
                },
              );
            }
            return http.Response.bytes(bytes, 200);
          });
          final progress = <int>[];
          final file = await UpdateDownload(client: makeClient())
              .run(value, onProgress: progress.add, directory: folder);
          expect(await file.readAsBytes(), bytes);
          expect(progress.last, bytes.length);
          await UpdateDownload(client: makeClient())
              .run(value, onProgress: progress.add, directory: folder);
          expect(requests, 2);
          expect(await folder.list().length, 1);
        },
      );
    }
    test(
      'rejects a bad asset, a downgrade and an untrusted redirect',
      () async {
        expect(
          release(url: '$releasesUrl/download/v8.0.0/app-release.apk')
              .downloadable,
          isFalse,
        );
        expect(release(digest: '').downloadable, isFalse);
        var requests = 0;
        for (final item in [release(tag: 'v1.0.0'), release()]) {
          final task = UpdateDownload(
            client: MockClient((_) async {
              requests++;
              return http.Response(
                '',
                302,
                headers: {'location': 'https://github.com.example.org/bad'},
              );
            }),
          );
          await expectLater(
            task.run(item, directory: folder, onProgress: (_) {}),
            throwsFormatException,
          );
        }
        expect(requests, 1);
        expect(await folder.list().isEmpty, isTrue);
      },
    );
    test(
      'bad hashes and partial downloads never replace a previous APK',
      () async {
        final prior = await File('${folder.path}/app-release.apk')
            .writeAsString('previous');
        for (final data in [bytes.sublist(1), bytes.reversed.toList()]) {
          final task = UpdateDownload(
            client: MockClient((_) async => http.Response.bytes(data, 200)),
          );
          await expectLater(
            task.run(release(), directory: folder, onProgress: (_) {}),
            throwsFormatException,
          );
          expect(await prior.readAsString(), 'previous');
          expect(await folder.list().length, 1);
        }
      },
    );
    test('cancel during transfer removes the temporary file', () async {
      late UpdateDownload task;
      task = UpdateDownload(
        client: MockClient((_) async => http.Response.bytes(bytes, 200)),
      );
      await expectLater(
        task.run(
          release(),
          directory: folder,
          onProgress: (_) => task.cancel(),
        ),
        throwsA(isA<http.RequestAbortedException>()),
      );
      expect(await folder.list().isEmpty, isTrue);
    });
  });
  testWidgets('cancel stays in the app and offers a retry', (tester) async {
    final task = _Transfer();
    await tester.pumpWidget(
      MaterialApp(
        home: UpdatePage(
          lookup: () async => release(),
          createDownload: () => task,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('下载更新'));
    await tester.pump();
    await tester.tap(find.text('取消下载'));
    expect(task.cancelled, isTrue);
    task.finish.completeError(http.RequestAbortedException());
    await tester.pumpAndSettle();
    expect(find.text('已取消下载'), findsOneWidget);
    expect(find.textContaining('下载更新'), findsOneWidget);
    expect(find.text('手动打开发布页'), findsNothing);
  });
  testWidgets('in-app APK download resumes after the user grants permission', (
    tester,
  ) async {
    const channel = MethodChannel('anime/native');
    final calls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call.method);
      if (call.method == 'installUpdate') {
        expect(call.arguments['version'], '9.0.1');
      }
      return calls.length != 1;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final task = _Transfer();
    await tester.pumpWidget(
      MaterialApp(
        home: UpdatePage(
          lookup: () async => release(),
          createDownload: () => task,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('手动打开发布页'), findsNothing);
    await tester.tap(find.textContaining('下载更新'));
    await tester.pump();
    expect(find.text('取消下载'), findsOneWidget);
    expect(calls, isEmpty);
    task.finish.complete(File('app-release.apk'));
    await tester.pumpAndSettle();
    expect(calls, ['installUpdate']);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls, ['installUpdate', 'canInstallUpdates', 'installUpdate']);
    expect(find.text('继续安装'), findsOneWidget);
  });
}
