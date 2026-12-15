import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:anime_flutter/data/library_store.dart';
import 'package:anime_flutter/domain/library_backup.dart';

void main() {
  sqfliteFfiInit();
  late LibraryStore store;
  setUp(() async {
    store = await LibraryStore.open(
      factory: databaseFactoryFfi,
      path: inMemoryDatabasePath,
    );
  });
  tearDown(() => store.close());
  test(
    'cloud merge writes only changed entries and skips identical syncs',
    () async {
      Future<int> writes() async =>
          (await store.database.rawQuery('SELECT total_changes() AS count'))
                  .single['count']
              as int;
      await store.setStatus(const Subject({'id': 10}), 'watching');
      const remote = {
        'id': 2,
        'collectionUpdatedAt': 10,
        'collectionStatus': 'planned',
        'images': {'small': 'cover'},
      };
      final before = await writes();
      expect(await store.mergeRemoteCollections([remote]), isTrue);
      expect(await writes(), before + 1);
      expect(await store.mergeRemoteCollections([remote]), isFalse);
      expect(
        await store.mergeRemoteCollections([
          {...remote, 'collectionUpdatedAt': 9},
        ]),
        isFalse,
      );
      expect(await writes(), before + 1);
      const history = {
        'id': 2,
        'watchedAt': 10,
        'progress': {'episodeNumber': 3},
      };
      expect(await store.mergeRemoteHistory([history]), isTrue);
      expect(await store.mergeRemoteHistory([history]), isFalse);
      expect(await writes(), before + 2);
      expect((await store.read()).collection, hasLength(2));
    },
  );

  test(
    'fullscreen control preference persists and survives backup roundtrip',
    () async {
      const key = 'anime-player-auto-hide-fullscreen';
      await store.setSetting(key, 'true');
      await store.setSetting('anime-player-decoder', 'software');
      final saved = await store.read();
      expect(saved.settings[key], 'true');
      final restored = LibraryBackup.decode(saved.encode());
      expect(restored.settings[key], 'true');
      expect(restored.settings['anime-player-decoder'], 'software');
      await store.setSetting(key, 'false');
      expect((await store.read()).settings[key], 'false');
    },
  );
  test(
    'rule bundle upgrades preserve overrides, disabled sources and deletions',
    () async {
      final rules = (jsonDecode(
        await File('assets/rules.json').readAsString(),
      ) as List).cast<JsonMap>();
      await store.setMetadata('rules-seeded', '1');
      await store.restore(
        const LibraryBackup(
          rules: [
            {'name': 'DM84', 'disabled': true, 'version': 'custom'},
            {'name': 'personal'},
          ],
        ),
      );
      await store.seedRules(rules);
      final installed = (await store.read()).rules;
      expect(installed, hasLength(12));
      expect(installed.where((row) => row['name'] == 'DM84').single, {
        'name': 'DM84',
        'disabled': true,
        'version': 'custom',
      });
      expect(installed.any((row) => row['name'] == 'AGE'), isFalse);
      expect(installed.any((row) => row['name'] == 'personal'), isTrue);
      await store.removeRecord('rules', 'Fantuan');
      await store.seedRules(rules);
      expect(
        (await store.read()).rules.any((row) => row['name'] == 'Fantuan'),
        isFalse,
      );
      await store.seedRules([
        ...rules,
        {'name': 'next'},
      ]);
      expect((await store.read()).rules, hasLength(12));
      expect(
        (await store.read()).rules.any((row) => row['name'] == 'next'),
        isTrue,
      );
    },
  );
  test('a clean install includes each new catalog rule once', () async {
    final rules = (jsonDecode(
      await File('assets/rules.json').readAsString(),
    ) as List).cast<JsonMap>();
    await store.seedRules(rules);
    await store.seedRules(rules);
    final saved = LibraryBackup.decode((await store.read()).encode());
    expect(saved.rules, hasLength(18));
    expect(
      saved.rules.map((row) => row['name']),
      containsAll([
        '7sefun',
        'cyfz',
        'dalvdm',
        'DM84',
        'Fantuan',
        'LMM',
        'mgnacg',
        'moonci',
        'mutefun',
        'xzh',
        'zakoway',
      ]),
    );
  });
  test(
    'default rules seed only once and never replace imported rules',
    () async {
      const rule = {'name': 'default'};
      await store.seedRules([rule]);
      expect((await store.read()).rules.single['name'], 'default');
      await store.database.delete(
        'records',
        where: 'section = ?',
        whereArgs: ['rules'],
      );
      await store.seedRules([rule]);
      expect((await store.read()).rules, isEmpty);
    },
  );
  test(
    'progress replaces one subject record and survives a new read',
    () async {
      await store.putHistory({
        'id': 42,
        'progress': {'position': 15},
      });
      await store.putHistory({
        'id': 42,
        'progress': {'position': 85},
      });
      final history = (await store.read()).history;
      expect(history, hasLength(1));
      expect(history.single['progress']['position'], 85);
    },
  );
  test(
    'collection changes preserve an excluded tombstone and survive a new read',
    () async {
      const subject = Subject({'id': 42, 'name': '测试番剧'});
      await store.setStatus(subject, 'watching');
      expect((await store.read()).collection.single['collectionPending'], true);
      await store.setStatus(subject, '');
      final row = (await store.read()).collection.single;
      expect(row['collectionExcluded'], true);
      expect(row['collectionStatus'], '');
      expect(row['title'], '测试番剧');
    },
  );
  test(
    'restore merges in one transaction and retains the before-import snapshot',
    () async {
      await store.setStatus(const Subject({'id': 42}), 'planned');
      final before = await store.read();
      await store.restore(
        const LibraryBackup(
          collection: [
            {
              'id': 99,
              'collectionStatus': 'completed',
              'collectionUpdatedAt': 100,
            },
          ],
        ),
      );
      expect((await store.read()).collection, hasLength(2));
      expect((await store.recovery())!.collection, before.collection);
      expect((await store.recovery())!.rules, before.rules);
    },
  );
  test(
    'a failed write rolls back both library and recovery snapshot',
    () async {
      await store.setStatus(const Subject({'id': 42}), 'watching');
      final before = await store.read();
      await store.database.execute(
        "CREATE TRIGGER reject_restore BEFORE INSERT ON settings BEGIN SELECT RAISE(ABORT, 'simulated disk write failure'); END;",
      );
      await expectLater(
        store.restore(const LibraryBackup(settings: {'anime-theme': 'dark'})),
        throwsA(isA<DatabaseException>()),
      );
      expect((await store.read()).collection, before.collection);
      expect(await store.recovery(), isNull);
    },
  );
}
