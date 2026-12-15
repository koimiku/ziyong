import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../domain/library_backup.dart';

class LibraryStore {
  LibraryStore(this.database);
  final Database database;

  static Future<LibraryStore> open({
    DatabaseFactory? factory,
    String? path,
  }) async {
    if (factory == null && Platform.isWindows) {
      sqfliteFfiInit();
      factory = databaseFactoryFfi;
    }
    factory ??= databaseFactory;
    path ??= p.join(
      (await getApplicationSupportDirectory()).path,
      'library.sqlite',
    );
    final db = await factory.openDatabase(
      path,
      options: OpenDatabaseOptions(
        version: 1,
        onOpen: (db) => db.execute(
          'CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
        ),
        onCreate: (db, version) async {
          await db.execute(
            'CREATE TABLE records (section TEXT NOT NULL, id TEXT NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(section, id))',
          );
          await db.execute(
            'CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
          );
          await db.execute(
            'CREATE TABLE recovery (id INTEGER PRIMARY KEY, payload TEXT NOT NULL)',
          );
        },
      ),
    );
    return LibraryStore(db);
  }

  Future<LibraryBackup> read([DatabaseExecutor? executor]) async {
    final db = executor ?? database;
    final records = await db.query('records');
    List<JsonMap> section(String name) => records
        .where((row) => row['section'] == name)
        .map((row) => jsonDecode(row['payload'] as String) as JsonMap)
        .toList();
    return LibraryBackup(
      collection: section('collection'),
      history: section('history'),
      rules: section('rules'),
      settings: {
        for (final row in await db.query('settings'))
          row['key'] as String: row['value'] as String,
      },
    );
  }

  Future<JsonMap> setStatus(Subject subject, String status) async {
    if (status.isNotEmpty && !collectionLabels.containsKey(status)) {
      throw ArgumentError('收藏状态无效');
    }
    return database.transaction((txn) async {
      final existing = await txn.query(
        'records',
        where: 'section = ? AND id = ?',
        whereArgs: ['collection', subject.id],
      );
      final previous = existing.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(existing.first['payload'] as String) as JsonMap;
      final now = DateTime.now().millisecondsSinceEpoch;
      final previousTime =
          (num.tryParse('${previous['collectionUpdatedAt']}') ?? 0).toInt();
      final row = {
        ...previous,
        ...subject.toCollection(),
        'collectionStatus': status,
        'collectionUpdatedAt': now > previousTime ? now : previousTime + 1,
        'collectionPending': status.isNotEmpty,
        'collectionExcluded': status.isEmpty,
      };
      await txn.insert('records', {
        'section': 'collection',
        'id': subject.id,
        'payload': jsonEncode(row),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return row;
    });
  }

  // Older installations recorded only "1". Treat the original seven as
  // already offered, including any sources the user subsequently removed.
  static const _originalRules = {
    'AGE',
    'akianime',
    'giriGiriLove',
    'xfdm',
    'gugu',
    'omofun',
    'xgcartoon',
  };

  Future<void> seedRules(List<JsonMap> rules) =>
      database.transaction((txn) async {
        final marker =
            (await txn.query(
                  'metadata',
                  columns: ['value'],
                  where: 'key = ?',
                  whereArgs: ['rules-seeded'],
                )).firstOrNull?['value']
                as String?;
        final fresh =
            marker == null &&
            (await txn.query(
              'records',
              columns: ['id'],
              where: 'section = ?',
              whereArgs: ['rules'],
              limit: 1,
            )).isEmpty;
        final offered = fresh
            ? <String>{}
            : marker == null || marker == '1'
            ? {..._originalRules}
            : (jsonDecode(marker) as List).cast<String>().toSet();
        final batch = txn.batch();
        for (final rule in rules) {
          final name = rule['name'] as String;
          if (!offered.add(name)) continue;
          batch.insert('records', {
            'section': 'rules',
            'id': name,
            'payload': jsonEncode(rule),
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        if (batch.length == 0 && marker != null && marker != '1') return;
        batch.insert('metadata', {
          'key': 'rules-seeded',
          'value': jsonEncode(offered.toList()),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await batch.commit(noResult: true);
      });

  Future<void> putHistory(JsonMap row) => database.transaction((txn) async {
    await txn.insert('records', {
      'section': 'history',
      'id': '${row['id']}',
      'payload': jsonEncode(row),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
    await txn.delete(
      'metadata',
      where: 'key = ?',
      whereArgs: ['history-excluded:${row['id']}'],
    );
  });

  // Keep unrelated sections (including the startup image) out of sync work.
  Future<Map<String, String>> _payloads(Transaction txn, String section) async {
    final rows = await txn.query(
      'records',
      columns: ['id', 'payload'],
      where: 'section = ?',
      whereArgs: [section],
    );
    return {
      for (final row in rows) row['id'] as String: row['payload'] as String,
    };
  }

  Future<bool> mergeRemoteCollections(List<JsonMap> incoming) =>
      database.transaction((txn) async {
        final local = await _payloads(txn, 'collection');
        final changed = <String, String>{};
        for (final row in incoming) {
          final id = '${row['id']}';
          final payload = changed[id] ?? local[id];
          final previous = payload == null
              ? null
              : jsonDecode(payload) as JsonMap;
          if (previous?['collectionPending'] == true ||
              previous?['collectionExcluded'] == true) {
            continue;
          }
          if (previous != null &&
              (num.tryParse('${previous['collectionUpdatedAt']}') ?? 0) >
                  (num.tryParse('${row['collectionUpdatedAt']}') ?? 0)) {
            continue;
          }
          final merged = jsonEncode({...?previous, ...row});
          if (merged != payload) changed[id] = merged;
        }
        if (changed.isEmpty) return false;
        final batch = txn.batch();
        for (final entry in changed.entries) {
          batch.insert('records', {
            'section': 'collection',
            'id': entry.key,
            'payload': entry.value,
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
        return true;
      });
  Future<void> acknowledgeCollection(JsonMap snapshot) =>
      database.transaction((txn) async {
        final rows = await txn.query(
          'records',
          where: 'section = ? AND id = ?',
          whereArgs: ['collection', '${snapshot['id']}'],
        );
        if (rows.isEmpty) return;
        final row = jsonDecode(rows.single['payload'] as String) as JsonMap;
        if (row['collectionUpdatedAt'] != snapshot['collectionUpdatedAt'] ||
            row['collectionStatus'] != snapshot['collectionStatus']) {
          return;
        }
        row['collectionPending'] = false;
        await txn.update(
          'records',
          {'payload': jsonEncode(row)},
          where: 'section = ? AND id = ?',
          whereArgs: ['collection', '${snapshot['id']}'],
        );
      });
  Future<void> removeRecord(String section, String id) =>
      database.transaction((txn) async {
        await txn.delete(
          'records',
          where: 'section = ? AND id = ?',
          whereArgs: [section, id],
        );
        if (section == 'history') {
          await txn.insert('metadata', {
            'key': 'history-excluded:$id',
            'value': '1',
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      });

  Future<bool> mergeRemoteHistory(
    List<JsonMap> incoming,
  ) => database.transaction((txn) async {
    final local = await _payloads(txn, 'history');
    final batch = txn.batch();
    final excluded =
        (await txn.query(
              'metadata',
              where: 'key LIKE ?',
              whereArgs: ['history-excluded:%'],
            ))
            .map((row) => '${row['key']}'.substring('history-excluded:'.length))
            .toSet();
    int number(dynamic progress) => progress is Map
        ? int.tryParse(
                RegExp(r'\d+').firstMatch(
                      '${progress['episodeNumber'] ?? progress['episodeLabel'] ?? ''}',
                    )?[0] ??
                    '',
              ) ??
              0
        : 0;
    for (final remote in incoming) {
      final id = '${remote['id']}';
      if (excluded.contains(id)) continue;
      final payload = local[id];
      final previous = payload == null ? null : jsonDecode(payload) as JsonMap;
      if (previous != null &&
          (number(previous['progress']) >= number(remote['progress']) ||
              (num.tryParse('${previous['watchedAt']}') ?? 0) >=
                  (num.tryParse('${remote['watchedAt']}') ?? 0))) {
        continue;
      }
      final merged = local[id] = jsonEncode({...?previous, ...remote});
      batch.insert('records', {
        'section': 'history',
        'id': id,
        'payload': merged,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    if (batch.length == 0) return false;
    await batch.commit(noResult: true);
    return true;
  });
  Future<String?> metadata(String key) async =>
      (await database.query(
            'metadata',
            where: 'key = ?',
            whereArgs: [key],
          )).firstOrNull?['value']
          as String?;
  Future<void> setMetadata(String key, String value) => database
      .insert('metadata', {
        'key': key,
        'value': value,
      }, conflictAlgorithm: ConflictAlgorithm.replace)
      .then((_) {});

  Future<void> setSetting(String key, String value) async {
    if (!backupSettings.contains(key)) throw ArgumentError('设置无效');
    await database.insert('settings', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> restore(LibraryBackup incoming) async {
    await database.transaction((txn) async {
      final before = await read(txn);
      final merged = before.merge(incoming);
      await txn.insert('recovery', {
        'id': 1,
        'payload': before.encode(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      await _write(txn, merged);
    });
  }

  Future<LibraryBackup?> recovery() async {
    final rows = await database.query('recovery', where: 'id = 1');
    return rows.isEmpty
        ? null
        : LibraryBackup.decode(rows.first['payload'] as String);
  }

  Future<void> _write(DatabaseExecutor txn, LibraryBackup value) async {
    await txn.delete('records');
    for (final entry in {
      'collection': value.collection,
      'history': value.history,
      'rules': value.rules,
    }.entries) {
      for (final row in entry.value) {
        if (entry.key == 'history') {
          await txn.delete(
            'metadata',
            where: 'key = ?',
            whereArgs: ['history-excluded:${row['id']}'],
          );
        }
        await txn.insert('records', {
          'section': entry.key,
          'id': '${row[entry.key == 'rules' ? 'name' : 'id']}',
          'payload': jsonEncode(row),
        });
      }
    }
    await txn.delete('settings');
    for (final entry in value.settings.entries) {
      await txn.insert('settings', {'key': entry.key, 'value': entry.value});
    }
  }

  Future<void> close() => database.close();
}
