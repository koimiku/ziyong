import 'package:anime_flutter/domain/library_backup.dart';
import 'package:anime_flutter/domain/source_match.dart';
import 'package:anime_flutter/rules/rule_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final rule = SourceRule({
    'name': 'test',
    'baseUrl': 'https://example.com/',
    'searchURL': '/?q=@keyword',
    'searchList': '//li',
    'searchName': '//a',
    'searchResult': '//a',
    'chapterRoads': '//ul',
    'chapterResult': '//a',
  });
  SourceHit hit(String title, [String? id]) =>
      SourceHit(rule, title, id ?? title);
  List<String> match(
    String keyword,
    List<String> names, {
    Iterable<String> aliases = const [],
  }) => SourceTitleMatcher(
    keyword,
    aliases: aliases,
  ).select(names.map(hit)).matches.map((item) => item.name).toList();

  test('full titles only, including short titles and numeric names', () {
    expect(match('K', ['K', 'K 第二季', 'K-ON!', 'AKB0048', 'K剧场版']), ['K']);
    expect(match('86', ['８６', '86 -不存在的战区-', '1986']), ['８６']);
    expect(
      match(
        '星海',
        ['Star Road', '星海（国语版）', '星海', '星海 OAD'],
        aliases: ['Star Road'],
      ),
      ['星海', '星海（国语版）', 'Star Road'],
    );
    expect(match('龙珠', ['龙珠超', '七龙珠', '龙珠Z', '龙珠 第一季', '龙珠（国语版）']), [
      '龙珠 第一季',
      '龙珠（国语版）',
    ]);
    expect(match('葬送的芙莉莲', ['葬送的芙莉莲【更新至第12集】', '葬送的芙莉莲 第二季', '芙莉莲', '其他作品']), [
      '葬送的芙莉莲【更新至第12集】',
    ]);
  });
  test('season forms agree without accepting other seasons, movies or side stories', () {
    expect(
      match(
        '星海 第二季',
        [
          '星海 第一季',
          '星海',
          '星海第２期',
          '星海 S02',
          '星海 Season 2',
          '星海 第十二季',
          '星海第二季 OVA',
          '剧场版 星海第二季',
          '星海第二季 外传',
          '星海第二季 特别篇',
          '星海第二季（下篇）',
          '星海第二季 [日语版] [1080P]',
        ],
        aliases: ['星海', '星海 第一季', '星海 第三季', 'Star Sea'],
      ),
      ['星海第２期', '星海 S02', '星海 Season 2', '星海第二季 [日语版] [1080P]'],
    );
    expect(match('星海 第十二季', ['星海第2季', '星海第12季']), ['星海第12季']);
    expect(match('星海 剧场版', ['星海', '劇場版 星海', '星海 OVA'], aliases: ['星海']), [
      '劇場版 星海',
    ]);
  });
  test(
    'only title metadata contributes aliases, original title before aliases',
    () {
      const subject = Subject({
        'name_cn': '星海 第二季',
        'name': '星の海 第2期',
        'infobox': [
          {
            'key': '别名',
            'value': [
              {'v': 'Star Sea 2nd Season'},
              {'value': '群星之海 第二季'},
            ],
          },
          {'key': '导演', 'value': '某导演'},
        ],
        'title_synonyms': ['海与星'],
      });
      expect(
        match(subject.title, [
          'SＴＡＲ-SEA Season 2',
          '星の海第二季',
          '群星之海 S2',
          '海与星',
          '海与星 第2季',
          '星海 第2季',
          '某导演 第2季',
          '星の海第一期',
        ], aliases: sourceAliases(subject)),
        ['星海 第2季', 'SＴＡＲ-SEA Season 2', '星の海第二季', '群星之海 S2', '海与星 第2季'],
      );
    },
  );
  test('rank before display limits, retain distinct versions and prefer a matching title for a repeated ID', () {
    final result = SourceTitleMatcher('星海', aliases: ['Star Sea']).select([
      hit('站内推荐', 'same'),
      for (var i = 0; i < 80; i++) hit('另一部番$i'),
      hit('Star Sea', 'same'),
      hit('星海', 'same'),
      for (var i = 0; i < 5; i++) hit('星海', 'same'),
      hit('星海', 'dub'),
    ], limit: 3);
    expect(result.matches.map((e) => e.source), ['same', 'dub']);
    expect(result.matches.first.name, '星海');
    expect(result.others.single.name, '另一部番0');
    expect(result.visible(true), hasLength(3));
  });
}
