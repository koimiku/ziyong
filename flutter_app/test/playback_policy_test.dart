import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:anime_flutter/domain/playback_policy.dart';
import 'package:anime_flutter/rules/rule_engine.dart';

void main() {
  test(
    'concurrent progress saves share a write, and failed writes can retry',
    () async {
      final writer = PlaybackProgressWriter();
      final first = Completer<void>();
      var writes = 0;
      Future<void> save(int episode, int milliseconds) => writer.save(
        line: 0,
        episode: episode,
        position: Duration(milliseconds: milliseconds),
        duration: const Duration(minutes: 24),
        persist: () async {
          writes++;
          if (writes == 1) await first.future;
          if (writes == 3) throw StateError('storage unavailable');
        },
      );
      final pause = save(0, 15001);
      final exit = save(0, 15002);
      expect(writes, 1);
      first.complete();
      await Future.wait([pause, exit]);
      await save(0, 15999);
      expect(writes, 1);
      await save(1, 15001);
      expect(writes, 2);
      await expectLater(save(1, 16000), throwsStateError);
      await save(1, 16000);
      expect(writes, 4);
    },
  );

  final source = SourceHit(
    SourceRule({
      'name': 'test',
      'baseUrl': 'https://example.com',
      'searchURL': '/?q=@keyword',
      'searchList': '//li',
      'searchName': '//a',
      'searchResult': '//a',
      'chapterRoads': '//ul',
      'chapterResult': '//a',
    }),
    '番剧',
    '/show/1',
  );
  const lines = [
    EpisodeLine('线路1', [Episode('1', '/1'), Episode('2', '/2')]),
  ];
  final saved = {
    'sourceName': 'test',
    'sourceUrl': '/show/1',
    'lineIndex': 0,
    'episodeIndex': 1,
    'position': 120,
    'duration': 1200,
    'percent': 10,
  };
  test('resume requires an exact source and valid episode', () {
    expect(resumePlayback(saved, source, lines), (
      line: 0,
      episode: 1,
      position: const Duration(seconds: 120),
    ));
    expect(
      resumePlayback({...saved, 'episodeIndex': 999}, source, lines).episode,
      0,
    );
    expect(
      resumePlayback({...saved, 'sourceUrl': '/other'}, source, lines).position,
      Duration.zero,
    );
    expect(
      resumePlayback({...saved, 'position': '-1'}, source, lines).position,
      Duration.zero,
    );
  });
  test('resume follows a unique episode label when a special is inserted', () {
    final progress = {...saved, 'episodeNumber': '2'};
    const reordered = EpisodeLine('线路1', [
      Episode('特别篇', '/sp'),
      Episode('1', '/1'),
      Episode('2', '/2'),
    ]);
    expect(resumePlayback(progress, source, [reordered]), (
      line: 0,
      episode: 2,
      position: const Duration(seconds: 120),
    ));
    for (final label in ['3', '2']) {
      const duplicate = EpisodeLine('线路1', [
        Episode('2', '/a'),
        Episode('2', '/b'),
      ]);
      final result = resumePlayback(
        {...saved, 'episodeNumber': label},
        source,
        [duplicate],
      );
      expect(result.position, Duration.zero);
    }
  });
  test('legacy source IDs resume their one-based episode and cloud progress opens the next episode', () {
    final legacy = {
      'sourceId': 'kazumi:test',
      'sourceName': 'test · 规则',
      'lineIndex': 0,
      'episodeNumber': 2,
      'position': 85,
      'duration': 1200,
    };
    expect(resumePlayback(legacy, source, lines), (
      line: 0,
      episode: 1,
      position: const Duration(seconds: 85),
    ));
    expect(
      resumePlayback(
        {'fromBangumi': true, 'episodeNumber': 1},
        source,
        lines,
      ).episode,
      1,
    );
  });
  test('completed episodes restart and seeking stays within media bounds', () {
    expect(
      resumePlayback({...saved, 'percent': '99'}, source, lines).position,
      Duration.zero,
    );
    expect(
      resumePlayback({...saved, 'position': 1190}, source, lines).position,
      Duration.zero,
    );
    expect(
      seekPosition(const Duration(seconds: 185), const Duration(seconds: 150)),
      const Duration(seconds: 150),
    );
    expect(
      seekPosition(const Duration(seconds: -5), const Duration(seconds: 150)),
      Duration.zero,
    );
  });
}
