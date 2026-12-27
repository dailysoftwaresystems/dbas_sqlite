// Several tabs taking turns with one database, on web.
//
// The page itself plays the other tab, in two ways. It takes the Web Locks
// that a tab takes (see dbas_sqlite_lease.js in DBAS.SQLite), or it starts a
// second worker that uses the same file. The library cannot tell the
// difference, because a lock belongs to a request and not to a page.
//
// Run on web:
//   cd example
//   flutter drive --driver=test_driver/integration_test.dart \
//     --target=integration_test/web_tabs_test.dart \
//     -d web-server --browser-name=chrome --headless
//
// Run it with and without the COOP/COEP headers: without them the
// single-worker fallback is tested instead of the pool.

import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:dbas_sqlite/dbas_sqlite.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
// ignore: depend_on_referenced_packages
import 'package:web/web.dart' as web;

/// Takes the database [name] as another tab would. Completes once this
/// "tab" has it, with a function that gives it back.
Future<void Function()> _takeAsOtherTab(String name) {
  final locks = web.window.navigator.locks;
  final granted = Completer<void Function()>();
  final released = Completer<JSAny?>();
  locks.request(
    'dbas_sqlite:$name',
    ((JSAny? _) {
      granted.complete(() => released.complete(null));
      return released.future.toJS;
    }).toJS,
  );
  // Queued first, asked second: the holder looks for waiters.
  locks.request(
    'dbas_sqlite:$name:signal',
    web.LockOptions(steal: true),
    ((JSAny? _) {}).toJS,
  );
  return granted.future;
}

/// Another tab with its own connection to the same database file.
class _OtherTab {
  _OtherTab._(this._worker) {
    _worker.onmessage = ((web.MessageEvent e) {
      final data = e.data as JSObject;
      final id = data['id'];
      if (id == null) return; // an event
      final reply = _replies.remove((id as JSNumber).toDartInt)!;
      final error = data['error'];
      error == null
          ? reply.complete(data['result'].dartify())
          : reply.completeError(StateError('${error.dartify()}'));
    }).toJS;
  }

  static const _libs = 'assets/packages/dbas_sqlite/web/libs';

  final web.Worker _worker;
  final _replies = <int, Completer<Object?>>{};
  int _nextId = 0;

  static Future<_OtherTab> open(String dbName) async {
    final base = web.window.location.href;
    final script = web.URL('$_libs/dbas_sqlite_worker.js', base).href;
    final tab = _OtherTab._(web.Worker(script.toJS));
    await tab.send('init', {
      'dbName': dbName,
      'role': 'writer',
      'libUrl': web.URL('$_libs/dbas_sqlite.js', base).href,
    });
    return tab;
  }

  Future<Object?> send(
    String action, [
    Map<String, Object?> payload = const {},
  ]) {
    final id = _nextId++;
    final reply = _replies[id] = Completer<Object?>();
    _worker.postMessage(
      {'id': id, 'action': action, 'payload': payload}.jsify(),
    );
    return reply.future;
  }

  Future<void> exec(String sql) => send('exec', {'sql': sql});

  Future<Object?> count() async {
    final rows = await send('query', {'sql': 'SELECT COUNT(*) AS n FROM t'});
    return ((rows! as List).single as Map)['n'];
  }

  Future<void> close() async {
    await send('close');
    _worker.terminate();
  }
}

Matcher _throwsInUse() => throwsA(
  isA<DbasSqliteException>()
      .having((e) => e.code, 'code', DbasSqliteErrorCode.databaseInUse)
      .having(
        (e) => e.subCategory,
        'subCategory',
        DbasSqliteSubCategory.databaseBusy,
      ),
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  Future<DbasSqlite> openFresh(String name) async {
    final db = await DbasSqlite.getInstance(dbName: name);
    await db.dropDb();
    final fresh = await DbasSqlite.getInstance(dbName: name);
    await fresh.openDb();
    await fresh.executeScript('CREATE TABLE t (id INTEGER PRIMARY KEY)');
    return fresh;
  }

  Future<Object?> count(DbasSqlite db) async =>
      (await db.prepareQuery('SELECT COUNT(*) FROM t')).executeScalar();

  testWidgets('onDatabaseChanged fires after another tab had the database', (
    tester,
  ) async {
    final db = await openFresh('tabs_changed.db');
    var changes = 0;
    db.onDatabaseChanged.listen((_) => changes++);
    await db.executeScript('INSERT INTO t VALUES (1)');
    expect(changes, 0);

    final giveBack = await _takeAsOtherTab('tabs_changed.db');
    giveBack();
    expect(await count(db), 1);
    await pumpEventQueue();
    expect(changes, 1);

    await db.closeDb();
    await db.dropDb();
  });

  testWidgets('calls fail with databaseInUse and work when made again', (
    tester,
  ) async {
    final db = await openFresh('tabs_in_use.db');
    final giveBack = await _takeAsOtherTab('tabs_in_use.db');

    // Together, because each of them waits 10 seconds.
    await Future.wait([
      expectLater(count(db), _throwsInUse()),
      expectLater(db.transaction((_) async {}), _throwsInUse()),
    ]);
    expect(db.isInTransaction, isFalse);

    giveBack();
    await db.transaction((tx) => tx.executeScript('INSERT INTO t VALUES (1)'));
    expect(await count(db), 1);

    await db.closeDb();
    await db.dropDb();
  });

  testWidgets('openDb and attachDb fail with databaseInUse, then work', (
    tester,
  ) async {
    final source = await openFresh('tabs_open.db');
    await source.closeDb();
    final db = await DbasSqlite.getInstance(dbName: 'tabs_open.db');
    final bytes = await db.getContent();

    final giveBack = await _takeAsOtherTab('tabs_open.db');
    await expectLater(db.openDb(), _throwsInUse());
    expect(db.isOpened(), isFalse);
    await expectLater(db.attachDb(bytes), _throwsInUse());

    giveBack();
    final attached = await db.attachDb(bytes);
    expect(await count(attached), 0);

    await attached.closeDb();
    await attached.dropDb();
  });

  testWidgets('a script runs beside an open reader of the same transaction', (
    tester,
  ) async {
    final db = await openFresh('tabs_script.db');
    await db.transaction((tx) async {
      await tx.executeScript('INSERT INTO t VALUES (1), (2)');
      final stmt = await tx.prepareQuery('SELECT id FROM t');
      final reader = await stmt.executeReader();
      expect(await reader.readRow(), isTrue);
      await tx.executeScript('INSERT INTO t VALUES (3)');
      await reader.close();
      await stmt.close();
    });
    expect(await count(db), 3);

    await db.closeDb();
    await db.dropDb();
  });

  testWidgets('phonetic works in a query and in an index', (tester) async {
    final db = await openFresh('tabs_phonetic.db');
    await db.executeScript('''
      CREATE TABLE person (name TEXT);
      CREATE INDEX ix_person_sound ON person (phonetic(name, 'pt-BR'));
      INSERT INTO person VALUES ('Philipe'), ('Felipe'), ('João');
    ''');
    const where =
        "FROM person WHERE phonetic(name, 'pt-BR') = "
        "phonetic('Filipe', 'pt-BR')";

    final found = await db.prepareQuery('SELECT group_concat(name) $where');
    expect(await found.executeScalar(), 'Philipe');

    final plan = await db.prepareQuery('EXPLAIN QUERY PLAN SELECT name $where');
    final reader = await plan.executeReader();
    expect(await reader.readRow(), isTrue);
    expect(reader.getColumnText(3), contains('ix_person_sound'));
    await reader.close();
    await plan.close();

    await db.closeDb();
    await db.dropDb();
  });

  testWidgets('two tabs write by turns and see each other\'s rows', (
    tester,
  ) async {
    final db = await openFresh('tabs_turns.db');
    final other = await _OtherTab.open('tabs_turns.db');

    for (var i = 0; i < 5; i++) {
      await db.transaction((tx) async {
        await tx.executeScript('INSERT INTO t VALUES (${3 * i + 1})');
        await tx.executeScript('INSERT INTO t VALUES (${3 * i + 2})');
      });
      expect(await other.count(), 3 * i + 2);
      await other.exec('INSERT INTO t VALUES (${3 * i + 3})');
      expect(await count(db), 3 * i + 3);
    }

    await other.close();
    await db.closeDb();
    await db.dropDb();
  });

  testWidgets('another tab waits for an open transaction and reader', (
    tester,
  ) async {
    final db = await openFresh('tabs_wait.db');
    await db.executeScript('INSERT INTO t VALUES (1), (2)');
    final other = await _OtherTab.open('tabs_wait.db');
    var written = false;
    late Future<void> write;
    void writeFromOtherTab(int id) {
      written = false;
      write = other
          .exec('INSERT INTO t VALUES ($id)')
          .then((_) => written = true);
    }

    await db.transaction((tx) async {
      await tx.executeScript('INSERT INTO t VALUES (3)');
      writeFromOtherTab(4);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(written, isFalse, reason: 'during the transaction');
      await tx.executeScript('INSERT INTO t VALUES (5)');
    });
    await write;

    final stmt = await db.prepareQuery('SELECT id FROM t');
    final reader = await stmt.executeReader();
    expect(await reader.readRow(), isTrue);
    writeFromOtherTab(6);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(written, isFalse, reason: 'while the reader is open');
    await reader.close();
    await stmt.close();
    await write;
    expect(await count(db), 6);

    await other.close();
    await db.closeDb();
    await db.dropDb();
  });

  testWidgets('attachDb replaces the database another tab has open', (
    tester,
  ) async {
    final db = await openFresh('tabs_attach.db');
    await db.executeScript('INSERT INTO t VALUES (1)');
    final bytes = await db.getContent();
    final other = await _OtherTab.open('tabs_attach.db');
    await other.exec('INSERT INTO t VALUES (2)');

    final attached = await db.attachDb(bytes);
    expect(await count(attached), 1);
    await expectLater(
      other.count(),
      throwsA(predicate((e) => '$e'.contains('DATABASE_REPLACED'))),
    );

    await other.close();
    await attached.closeDb();
    await attached.dropDb();
  });

  testWidgets('databaseReplaced after another tab deletes the database', (
    tester,
  ) async {
    final db = await openFresh('tabs_replaced.db');
    final other = await _OtherTab.open('tabs_replaced.db');
    await other.send('drop');

    await expectLater(
      count(db),
      throwsA(
        isA<DbasSqliteException>().having(
          (e) => e.code,
          'code',
          DbasSqliteErrorCode.databaseReplaced,
        ),
      ),
    );
    await db.closeDb();
    await db.openDb();
    await db.executeScript('CREATE TABLE t (id INTEGER PRIMARY KEY)');
    expect(await count(db), 0);

    await other.close();
    await db.closeDb();
    await db.dropDb();
  });

  // DBAS.SQLite tests the browser's real quota. This limit gives the same
  // SQLITE_FULL without needing one.
  testWidgets('full storage is sqliteCode 13', (tester) async {
    final db = await openFresh('tabs_full.db');
    await db.executeScript(
      'CREATE TABLE b (data BLOB); PRAGMA max_page_count = 20',
    );
    await expectLater(
      db.executeScript('INSERT INTO b VALUES (zeroblob(1000000))'),
      throwsA(
        isA<DbasSqliteException>()
            .having((e) => e.sqliteCode, 'sqliteCode', 13)
            .having(
              (e) => e.subCategory,
              'subCategory',
              DbasSqliteSubCategory.diskFull,
            ),
      ),
    );
    await db.executeScript(
      'PRAGMA max_page_count = 1000000; INSERT INTO t VALUES (1)',
    );
    expect(await count(db), 1);

    await db.closeDb();
    await db.dropDb();
  });
}
