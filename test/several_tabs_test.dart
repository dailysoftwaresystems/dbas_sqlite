// What DbasSqlite does when tabs take turns with one web database. The
// platform is a fake, so this needs neither a browser nor the native library.
import 'dart:async';

import 'package:dbas_sqlite/dbas_sqlite.dart';
import 'package:dbas_sqlite/src/dbas_sqlite_platform.dart';
import 'package:dbas_sqlite/src/native/dbas_sqlite_native_interface.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeTab extends DbasSqliteNativeInterface {
  _FakeTab(super.dbName);

  final changes = StreamController<void>.broadcast();
  final executed = <String>[];
  DbasSqliteException? nextError;
  bool _open = false;

  void _throwNextError() {
    final error = nextError;
    nextError = null;
    if (error != null) throw error;
  }

  @override
  Stream<void> get onDatabaseChanged => changes.stream;

  @override
  Future<void> initialize() async {}

  @override
  Future<int> createPool(String path, int readerCount) async {
    _throwNextError();
    _open = true;
    return 1;
  }

  @override
  int poolGetWriter(int poolPtr) => 1;

  @override
  bool isOpened(int dbPtr) => _open;

  @override
  Future<void> closePool(int poolPtr) async => _open = false;

  @override
  Future<int> executeSql(int dbPtr, String sql) async {
    _throwNextError();
    executed.add(sql);
    return 0;
  }

  // The WAL settings and the checkpoint of closeDb are not under test.
  @override
  Future<({int handle, int columnCount, List<String> columnNames})>
  prepareQuery(int dbPtr, String sql) async {
    _throwNextError();
    return (handle: 0, columnCount: 0, columnNames: const <String>[]);
  }

  @override
  String? getLastDbError(int dbPtr) => null;

  @override
  int getAffectedRows(int dbPtr) => 1;

  @override
  int? getErrorCode(int dbPtr) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

DbasSqliteException _inUse() => DbasSqliteException.sqlite(
  DbasSqliteErrorCode.databaseInUse,
  'in use',
  sqliteCode: 5,
);

Matcher _throwsCode(DbasSqliteErrorCode code) =>
    throwsA(isA<DbasSqliteException>().having((e) => e.code, 'code', code));

void main() {
  var seq = 0;

  Future<(DbasSqlite, _FakeTab)> newDb() async {
    final name = 'several_tabs_${seq++}.db';
    final tab = _FakeTab(name);
    DbasSqlitePlatform.debugInjectDelegate(name, tab);
    addTearDown(DbasSqlitePlatform.debugResetDelegates);
    return (await DbasSqlite.getInstance(dbName: name), tab);
  }

  test('databaseInUse reads as busy, databaseReplaced as not opened', () {
    final inUse = _inUse();
    expect(inUse.category, DbasSqliteErrorCategory.busyOrCancelled);
    expect(inUse.subCategory, DbasSqliteSubCategory.databaseBusy);
    expect(
      DbasSqliteErrorCode.databaseReplaced.category,
      DbasSqliteErrorCategory.notOpened,
    );
  });

  test('onDatabaseChanged reaches every listener, once per change', () async {
    final (db, tab) = await newDb();
    var first = 0;
    var second = 0;
    db.onDatabaseChanged.listen((_) => first++);
    await db.openDb();
    db.onDatabaseChanged.listen((_) => second++);

    tab.changes.add(null);
    await pumpEventQueue();

    expect((first, second), (1, 1));
    await db.closeDb();
  });

  test('one onDatabaseChanged listener survives closeDb and openDb', () async {
    final (db, tab) = await newDb();
    var events = 0;
    var done = false;
    final subscription = db.onDatabaseChanged.listen(
      (_) => events++,
      onDone: () => done = true,
    );
    addTearDown(subscription.cancel);

    await db.openDb();
    tab.changes.add(null);
    await pumpEventQueue();
    expect(events, 1);

    await db.closeDb();
    tab.changes.add(null);
    await pumpEventQueue();
    expect(events, 1, reason: 'quiet while closed');
    expect(done, isFalse);

    await db.openDb();
    tab.changes.add(null);
    await pumpEventQueue();
    expect(events, 2);
    await db.closeDb();
  });

  test('openDb can be called again after databaseInUse', () async {
    final (db, tab) = await newDb();
    tab.nextError = _inUse();
    await expectLater(
      db.openDb(),
      _throwsCode(DbasSqliteErrorCode.databaseInUse),
    );
    expect(db.isOpened(), isFalse);

    await db.openDb();
    expect(db.isOpened(), isTrue);
    await db.closeDb();
  });

  test(
    'a BEGIN that fails with databaseInUse leaves no transaction or lock',
    () async {
      final (db, tab) = await newDb();
      await db.openDb();
      tab.executed.clear();
      tab.nextError = _inUse();
      var ran = false;
      await expectLater(
        db.transaction((_) async => ran = true),
        _throwsCode(DbasSqliteErrorCode.databaseInUse),
      );
      expect(ran, isFalse);
      expect(db.isInTransaction, isFalse);
      expect(tab.executed, isEmpty, reason: 'nothing began, so no ROLLBACK');

      await db.transaction((_) async => ran = true);
      expect(ran, isTrue);
      expect(tab.executed, ['BEGIN TRANSACTION', 'COMMIT']);
      await db.closeDb();
    },
  );

  test('a write that fails with databaseInUse can be made again', () async {
    final (db, tab) = await newDb();
    await db.openDb();
    final stmt = await db.prepareQuery('DELETE FROM t');
    tab.nextError = _inUse();
    await expectLater(
      stmt.executeSql(),
      _throwsCode(DbasSqliteErrorCode.databaseInUse),
    );
    // Would time out if the writer lock were still held.
    await db.executeScript('DELETE FROM t');
    await stmt.close();
    await db.closeDb();
  });
}
