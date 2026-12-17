import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:anime_flutter/features/player_controls.dart';
import 'package:anime_flutter/features/episode_panel.dart';
import 'package:anime_flutter/rules/rule_engine.dart';

void main() {
  testWidgets(
    'toolbar gaps block video taps while buttons and hold events work',
    (tester) async {
      var background = 0, clicks = 0, starts = 0, ends = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => background++,
                  ),
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: 80,
                  child: ControlHitRegion(
                    onStart: () => starts++,
                    onEnd: () => ends++,
                    child: Row(
                      children: [
                        const Expanded(child: SizedBox()),
                        IconButton(
                          onPressed: () => clicks++,
                          icon: const Icon(Icons.settings),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tapAt(const Offset(40, 40));
      expect(background, 0);
      expect(starts, 1);
      expect(ends, 1);
      await tester.tap(find.byType(IconButton));
      expect(clicks, 1);
      expect(background, 0);
      final held = await tester.startGesture(const Offset(40, 40));
      await tester.pump(const Duration(seconds: 7));
      expect(starts, 3);
      expect(ends, 2);
      await held.cancel();
      expect(ends, 3);
      expect(background, 0);
      await tester.tapAt(const Offset(40, 200));
      expect(background, 1);
    },
  );
  testWidgets('portrait opens at the playing episode and offers one-tap next', (
    tester,
  ) async {
    (int, int)? chosen;
    final lines = [
      EpisodeLine(
        '线路一',
        List.generate(1000, (i) => Episode('第${i + 1}集', '$i')),
      ),
      const EpisodeLine('线路二', [Episode('特别篇', 'special')]),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 410,
            child: EpisodePanel(
              source: '测试来源',
              lines: lines,
              line: 0,
              episode: 783,
              onSelect: (l, e) => chosen = (l, e),
              onClose: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('共 1000 集'), findsOneWidget);
    expect(find.text('第784集'), findsNWidgets(2));
    expect(find.text('第1集'), findsNothing);
    await tester.tap(find.text('下一集'));
    expect(chosen, (0, 784));
    await tester.tap(find.text('线路二'));
    await tester.pumpAndSettle();
    expect(find.text('特别篇'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets(
    'narrow line picker resumes on a late tab and locates the matching episode',
    (tester) async {
      final lines = List.generate(
        10,
        (line) => EpisodeLine(
          '播放线路${line + 1}',
          List.generate(100, (i) => Episode('第${i + 1}集', '$line/$i')),
        ),
      );
      (int, int)? chosen;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: 310,
              child: EpisodePanel(
                lines: lines,
                line: 9,
                episode: 70,
                onSelect: (l, e) => chosen = (l, e),
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('线路 10').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('全部线路'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(CheckedPopupMenuItem<int>, '线路 9'));
      await tester.pumpAndSettle();
      expect(chosen, isNull);
      await tester.tap(find.text('第71集'));
      expect(chosen, (8, 70));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('episode panel builds lazily and selects the displayed line', (
    tester,
  ) async {
    (int, int)? chosen;
    final lines = [
      EpisodeLine(
        '线路一',
        List.generate(1000, (i) => Episode('第${i + 1}集', '$i')),
      ),
      const EpisodeLine('线路二', [Episode('特别篇', 'special')]),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 320,
            child: EpisodePanel(
              lines: lines,
              line: 0,
              episode: 0,
              onSelect: (l, e) => chosen = (l, e),
              onClose: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('第1000集'), findsNothing);
    await tester.tap(find.text('线路二'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('特别篇'));
    expect(chosen, (1, 0));
    expect(tester.takeException(), isNull);
  });
}
