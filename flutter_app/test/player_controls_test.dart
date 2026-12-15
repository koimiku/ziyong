import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:anime_flutter/features/player_controls.dart';

void main() {
  Future<void> mount(
    WidgetTester tester, {
    required Size size,
    required bool full,
    bool visible = true,
    PlaybackTimeline? timeline,
    bool failed = false,
    VoidCallback? onFullscreen,
    VoidCallback? onEpisodes,
    ValueChanged<Duration>? onSeek,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final capture = Platform.environment['ANIME_CAPTURE_DIR'];
    if (capture != null && Platform.isWindows) {
      await tester.runAsync(() async {
        final loader = FontLoader('QA')
          ..addFont(
            File('C:/Windows/Fonts/msyh.ttc')
                .readAsBytes()
                .then((bytes) => ByteData.sublistView(bytes)),
          );
        await loader.load();
        final icons = FontLoader('MaterialIcons')
          ..addFont(
            File(
              '../.tools/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
            ).readAsBytes().then((bytes) => ByteData.sublistView(bytes)),
          );
        await icons.load();
      });
    }
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(
          fontFamily: capture == null ? null : 'QA',
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xffa64272),
            brightness: Brightness.dark,
          ),
        ),
        home: Scaffold(
          body: RepaintBoundary(
            key: const ValueKey('capture'),
            child: ColoredBox(
              color: const Color(0xff161b23),
              child: PlayerControls(
                full: full,
                visible: visible,
                playing: true,
                loading: false,
                failed: failed,
                timeline:
                    timeline ??
                    (PlaybackTimeline()..update(
                      position: const Duration(minutes: 4, seconds: 32),
                      duration: const Duration(minutes: 24),
                    )),
                title: '属于今天的故事',
                subtitle: '播放线路 1 · 第 03 集',
                rate: 1,
                onPlay: () {},
                onFullscreen: onFullscreen ?? () {},
                onEpisodes: onEpisodes ?? () {},
                onSettings: () {},
                onSkip: () {},
                onSeek: onSeek ?? (_) {},
                onSeekStart: () {},
                onActivity: () {},
                onNext: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('progress changes only refresh the visible timeline', (
    tester,
  ) async {
    final timeline = PlaybackTimeline()
      ..update(duration: const Duration(minutes: 2));
    addTearDown(timeline.dispose);
    const size = Size(812, 375);
    await mount(tester, size: size, full: true, timeline: timeline);
    final title = tester.widget<Text>(find.text('属于今天的故事'));
    final slider = tester.widget<Slider>(find.byType(Slider));
    for (var i = 1; i < 100; i++) {
      timeline.update(position: Duration(milliseconds: i * 10));
    }
    await tester.pump();
    expect(timeline.position.inMilliseconds, 990);
    expect(tester.widget<Slider>(find.byType(Slider)), same(slider));
    timeline.update(
      position: const Duration(seconds: 10),
      buffer: const Duration(seconds: 40),
    );
    await tester.pump();
    expect(tester.widget<Text>(find.text('属于今天的故事')), same(title));
    expect(find.text('00:10 / 02:00'), findsOneWidget);
    expect(
      tester.widget<Slider>(find.byType(Slider)).secondaryTrackValue,
      40000,
    );
    await mount(
      tester,
      size: size,
      full: true,
      visible: false,
      timeline: timeline,
    );
    final hidden = tester.widget<Slider>(find.byType(Slider));
    timeline.update(position: const Duration(seconds: 35));
    await tester.pump();
    expect(tester.widget<Slider>(find.byType(Slider)), same(hidden));
    await mount(tester, size: size, full: true, timeline: timeline);
    expect(find.text('00:35 / 02:00'), findsOneWidget);
    timeline.reset();
    await tester.pump();
    expect(find.text('00:00 / 00:00'), findsOneWidget);
    expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
  });

  testWidgets(
    'compact fullscreen remains a large reachable target when controls are hidden',
    (tester) async {
      var taps = 0;
      await mount(
        tester,
        size: const Size(320, 180),
        full: false,
        visible: false,
        onFullscreen: () => taps++,
      );
      final button = find.widgetWithText(TextButton, '全屏').hitTestable();
      expect(tester.getSize(button).height, greaterThanOrEqualTo(48));
      await tester.tap(button);
      expect(taps, 1);
      expect(tester.takeException(), isNull);
      expect(playerControlsTimeout.inSeconds, greaterThanOrEqualTo(8));
    },
  );
  testWidgets(
    'failed media retains episode and exit actions without a hide button',
    (tester) async {
      var exits = 0, episodes = 0;
      await mount(
        tester,
        size: const Size(568, 320),
        full: true,
        failed: true,
        onFullscreen: () => exits++,
        onEpisodes: () => episodes++,
      );
      await tester.tap(find.text('选集'));
      expect(episodes, 1);
      await tester.tap(find.widgetWithText(TextButton, '退出全屏'));
      expect(exits, 1);
      expect(find.byTooltip('收起控制栏'), findsNothing);
      expect(
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, Icons.pause_rounded),
            )
            .onPressed,
        isNull,
      );
      expect(tester.takeException(), isNull);
    },
  );
  for (final size in [
    const Size(320, 180),
    const Size(568, 320),
    const Size(812, 375),
  ]) {
    testWidgets(
      'player controls fit $size and seeking is committed only on release',
      (tester) async {
        final seeks = <Duration>[];
        await mount(
          tester,
          size: size,
          full: size.width > 400,
          onSeek: seeks.add,
        );
        expect(tester.takeException(), isNull);
        final slider = find.byType(Slider);
        final gesture = await tester.startGesture(tester.getCenter(slider));
        await gesture.moveBy(const Offset(20, 0));
        await tester.pump();
        await gesture.moveBy(const Offset(20, 0));
        await tester.pump();
        expect(seeks, isEmpty);
        await gesture.up();
        await tester.pump();
        expect(seeks, hasLength(1));
        final capture = Platform.environment['ANIME_CAPTURE_DIR'];
        if (capture != null && size.width == 812) {
          await tester.pumpAndSettle();
          await tester.runAsync(() async {
            final boundary = tester.renderObject<RenderRepaintBoundary>(
              find.byKey(const ValueKey('capture')),
            );
            final image = await boundary.toImage(pixelRatio: 1.5);
            final bytes = await image.toByteData(
              format: ui.ImageByteFormat.png,
            );
            await Directory(capture).create(recursive: true);
            await File('$capture/player-fullscreen.png')
                .writeAsBytes(bytes!.buffer.asUint8List());
            image.dispose();
          });
        }
      },
    );
  }
}
