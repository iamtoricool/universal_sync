import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:universal_sync/testing.dart';
import 'package:universal_sync/universal_sync.dart';

import 'support/entities.dart';
import 'support/rig.dart';
import 'support/test_db.dart';

final class _MutableSession implements SyncSession {
  _MutableSession(this._userId);

  final StreamController<String?> _controller = StreamController<String?>.broadcast();
  String? _userId;

  @override
  String? get userId => _userId;

  @override
  Stream<String?> get userIdChanges => _controller.stream;

  void switchTo(String? id) {
    _userId = id;
    _controller.add(id);
  }

  Future<void> close() => _controller.close();
}

Future<void> legacyTask(TestDatabase db) => db
    .into(db.tasks)
    .insert(
      TasksCompanion.insert(
        id: 'legacy',
        title: 'existing',
        updatedAt: DateTime.utc(2025),
      ),
    );

/// Seeds [count] zero-padded rows into the tasks and notes tables.
Future<void> seedRows(TestDatabase db, {required int count}) async {
  for (var i = 0; i < count; i++) {
    final suffix = i.toString().padLeft(3, '0');
    await db
        .into(db.tasks)
        .insert(
          TasksCompanion.insert(
            id: 't$suffix',
            title: 'task $i',
            updatedAt: DateTime.utc(2025),
          ),
        );
    await db
        .into(db.notes)
        .insert(
          NotesCompanion.insert(
            id: 'n$suffix',
            body: 'note $i',
            updatedAt: DateTime.utc(2025),
          ),
        );
  }
}

/// Delegates to a real entity but can throw inside a chunk transaction,
/// simulating a process killed mid-bootstrap.
final class _InterruptingEntity implements SyncEntityBase {
  _InterruptingEntity(this._inner);

  final SyncEntityBase _inner;

  /// When set, the [keyPartsFromJsonRow] call at or after this zero-based
  /// index throws.
  int? failAtKeyCall;
  int _keyCalls = 0;

  /// Invoked with the call index before each key derivation. Tests use it to
  /// cancel a token partway through a run.
  void Function(int call)? onKeyCall;

  @override
  SyncEntityRef get ref => _inner.ref;

  @override
  List<String> get expectedColumns => _inner.expectedColumns;

  @override
  List<Object?> keyPartsFromJsonRow(Map<String, Object?> row) {
    final call = _keyCalls++;
    onKeyCall?.call(call);
    if (failAtKeyCall != null && call >= failAtKeyCall!) {
      throw StateError('process killed mid-bootstrap');
    }
    return _inner.keyPartsFromJsonRow(row);
  }

  @override
  String keyJsonOfParts(List<Object?> parts) => _inner.keyJsonOfParts(parts);

  @override
  Uint8List keyHashOfParts(List<Object?> parts) => _inner.keyHashOfParts(parts);

  @override
  Future<void> applyRemoteRow(GeneratedDatabase db, Map<String, Object?> row) => _inner.applyRemoteRow(db, row);

  @override
  Future<bool> deleteByParts(GeneratedDatabase db, List<Object?> parts) => _inner.deleteByParts(db, parts);

  @override
  Future<Map<String, Object?>?> readLocalByParts(GeneratedDatabase db, List<Object?> parts) =>
      _inner.readLocalByParts(db, parts);

  @override
  Future<List<Map<String, Object?>>> readAllLocal(GeneratedDatabase db) => _inner.readAllLocal(db);

  @override
  Future<int> deleteAllLocal(GeneratedDatabase db) => _inner.deleteAllLocal(db);

  @override
  DateTime? updatedAtFromJson(Map<String, Object?> row) => _inner.updatedAtFromJson(row);

  @override
  String? ownerFromJson(Map<String, Object?> row) => _inner.ownerFromJson(row);
}

/// A database + engine wired for the two-entity bootstrap tests.
final class _BootstrapHarness {
  _BootstrapHarness(this.db, this.sync, this.tasks);

  final TestDatabase db;
  final UniversalSync<TestDatabase> sync;
  final _InterruptingEntity tasks;

  static Future<_BootstrapHarness> create({
    required int rows,
    int chunkSize = 2,
    List<SyncEntityBase> Function(TestDatabase db)? entities,
  }) async {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final db = TestDatabase(NativeDatabase.memory());
    await seedRows(db, count: rows);
    final tasks = _InterruptingEntity(tasksEntity(db));
    final sync = await UniversalSync.open<TestDatabase>(
      database: db,
      entities: entities?.call(db) ?? <SyncEntityBase>[tasks, notesEntity(db)],
      transport: FakeTransport(),
      options: SyncOptions(
        clock: TestClock(DateTime.utc(2026)),
        backoff: const FixedBackoff(Duration.zero),
        bootstrapChunkSize: chunkSize,
      ),
      bootstrap: const UploadLocal(),
    );
    return _BootstrapHarness(db, sync, tasks);
  }

  Future<void> dispose() async {
    await sync.dispose();
    await db.close();
  }
}

/// Order-independent snapshot of the outbox payloads.
Future<List<String>> outboxSnapshot(TestDatabase db) async {
  final rows = await db
      .customSelect('SELECT entity, key_json, kind, row_json FROM us_outbox ORDER BY entity, key_json')
      .get();
  return [
    for (final row in rows) '${row.data['entity']}|${row.data['key_json']}|${row.data['kind']}|${row.data['row_json']}',
  ];
}

void main() {
  test('SkipBootstrap marks the first run done exactly once', () async {
    final rig = await TestRig.create(bootstrap: const SkipBootstrap());
    addTearDown(rig.dispose);

    expect((await rig.sync.bootstrap()).pushed, 0);
    expect(await rig.sync.schema.metaValue('bootstrap_done'), '1');
    expect((await rig.sync.bootstrap()).coalesced, 0);
  });

  test('UploadLocal queues existing rows and pushes them', () async {
    final rig = await TestRig.create(
      bootstrap: const UploadLocal(),
      prepare: legacyTask,
    );
    addTearDown(rig.dispose);

    final bootstrapReport = await rig.sync.bootstrap();
    expect(bootstrapReport.coalesced, 1);
    expect((await rig.sync.diagnostics()).pending, 1);

    await rig.sync.drain();
    expect(rig.server.rowsFor('tasks').single['id'], 'legacy');
  });

  test('MergeByUpdatedAt uses the same upload path', () async {
    final rig = await TestRig.create(
      bootstrap: const MergeByUpdatedAt(),
      prepare: legacyTask,
    );
    addTearDown(rig.dispose);

    final report = await rig.sync.syncNow(push: true, pull: true);

    expect(report.pushed, 1);
    expect(rig.server.rowsFor('tasks').single['id'], 'legacy');
  });

  test('ServerWinsBootstrap resets existing cursors', () async {
    final rig = await TestRig.create(bootstrap: const ServerWinsBootstrap());
    addTearDown(rig.dispose);
    await rig.sync.journal.setCursor('tasks', const OpaqueCursor('42'));

    await rig.sync.bootstrap();

    expect(await rig.sync.journal.cursorFor('tasks'), isNull);
    expect(await rig.sync.schema.metaValue('bootstrap_done'), '1');
  });

  test('syncNow runs bootstrap once then syncs', () async {
    final rig = await TestRig.create(
      bootstrap: const UploadLocal(),
      prepare: legacyTask,
    );
    addTearDown(rig.dispose);

    await rig.sync.syncNow(push: true, pull: true);
    await rig.sync.syncNow(push: true, pull: true);

    expect(rig.server.rowsFor('tasks'), hasLength(1));
    expect(rig.server.pushedSequences, hasLength(1));
  });

  test('chunked bootstrap uploads every row across entities', () async {
    final harness = await _BootstrapHarness.create(rows: 5);
    addTearDown(harness.dispose);

    final report = await harness.sync.bootstrap();

    expect(report.coalesced, 10);
    expect(await harness.sync.schema.metaValue('bootstrap_done'), '1');
    expect(await harness.sync.schema.metaValue('bootstrap_progress'), '');
    expect((await harness.sync.diagnostics()).pending, 10);
  });

  test('an interrupted bootstrap resumes and matches a one-shot run', () async {
    final reference = await _BootstrapHarness.create(rows: 5);
    addTearDown(reference.dispose);
    await reference.sync.bootstrap();
    final expected = await outboxSnapshot(reference.db);

    final resumed = await _BootstrapHarness.create(rows: 5);
    addTearDown(resumed.dispose);

    // Chunks of two: t000/t001 and t002/t003 commit, then the third chunk
    // throws while enqueuing t004.
    resumed.tasks.failAtKeyCall = 4;
    await expectLater(resumed.sync.bootstrap(), throwsStateError);

    expect(await resumed.sync.schema.metaValue('bootstrap_done'), isNot('1'));
    final afterInterrupt = await outboxSnapshot(resumed.db);
    expect(afterInterrupt, hasLength(4));
    expect(afterInterrupt, everyElement(startsWith('tasks|')));
    expect(await resumed.sync.schema.metaValue('bootstrap_progress'), contains('"entity":"tasks"'));

    // A rerun resumes at t004 instead of restarting the entity.
    resumed.tasks.failAtKeyCall = null;
    final report = await resumed.sync.bootstrap();

    expect(report.coalesced, 6, reason: 't004 plus all five notes');
    expect(await resumed.sync.schema.metaValue('bootstrap_done'), '1');
    expect(await outboxSnapshot(resumed.db), expected);
  });

  test('resuming does not rewrite rows already committed', () async {
    final harness = await _BootstrapHarness.create(rows: 5);
    addTearDown(harness.dispose);

    harness.tasks.failAtKeyCall = 4;
    await expectLater(harness.sync.bootstrap(), throwsStateError);
    final committed = await harness.db
        .customSelect('SELECT sequence, entity, key_json FROM us_outbox ORDER BY sequence')
        .get();
    expect(committed, hasLength(4));

    harness.tasks.failAtKeyCall = null;
    await harness.sync.bootstrap();

    final afterResume = await harness.db
        .customSelect('SELECT sequence, entity, key_json FROM us_outbox ORDER BY sequence')
        .get();
    // The first four rows keep their sequences: they were coalesced, not
    // deleted and re-inserted.
    expect(
      [for (final row in afterResume.take(4)) row.data],
      [for (final row in committed) row.data],
    );
    expect(afterResume, hasLength(10));
  });

  test('cancelling bootstrap commits nothing and stays resumable', () async {
    final harness = await _BootstrapHarness.create(rows: 4);
    addTearDown(harness.dispose);

    final token = SyncCancelToken()..cancel();
    final report = await harness.sync.bootstrap(cancel: token);

    expect(report.coalesced, 0);
    expect(await harness.sync.schema.metaValue('bootstrap_done'), isNot('1'));
    expect(await outboxSnapshot(harness.db), isEmpty);

    final resumed = await harness.sync.bootstrap();
    expect(resumed.coalesced, 8);
    expect(await harness.sync.schema.metaValue('bootstrap_done'), '1');
  });

  test('cancelling between chunks keeps committed chunks but not completion', () async {
    final harness = await _BootstrapHarness.create(rows: 4);
    addTearDown(harness.dispose);

    // Cancel while enqueuing the first chunk (chunk size 2). That chunk still
    // commits — cancellation is checked between chunks, like drain() — but the
    // run must stop instead of working through the remaining rows.
    final token = SyncCancelToken();
    harness.tasks.onKeyCall = (call) {
      if (call == 0) token.cancel();
    };

    final report = await harness.sync.bootstrap(cancel: token);

    expect(report.coalesced, 2, reason: 'only the first chunk committed');
    expect(await harness.sync.schema.metaValue('bootstrap_done'), isNot('1'));
    expect(await harness.sync.schema.metaValue('bootstrap_progress'), isNotEmpty);
    expect(await outboxSnapshot(harness.db), hasLength(2));
  });

  test('a cancelled run over empty entities is not recorded as done', () async {
    // Cancelled from the start with nothing to upload: the loop body never
    // runs, so only the trailing guard can keep the run resumable.
    final harness = await _BootstrapHarness.create(rows: 0);
    addTearDown(harness.dispose);

    final token = SyncCancelToken()..cancel();
    final report = await harness.sync.bootstrap(cancel: token);

    expect(report.coalesced, 0);
    expect(await harness.sync.schema.metaValue('bootstrap_done'), isNot('1'));

    // An uncancelled rerun does complete.
    expect((await harness.sync.bootstrap()).coalesced, 0);
    expect(await harness.sync.schema.metaValue('bootstrap_done'), '1');
  });

  test('cancellation is observed on a trailing empty entity', () async {
    // The tasks entity has one row and the notes entity is empty, so the notes
    // iteration runs with an empty body after the cancel lands.
    final db = TestDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db
        .into(db.tasks)
        .insert(
          TasksCompanion.insert(
            id: 't001',
            title: 'only task',
            updatedAt: DateTime.utc(2025),
          ),
        );
    final tasks = _InterruptingEntity(tasksEntity(db));
    final sync = await UniversalSync.open<TestDatabase>(
      database: db,
      entities: <SyncEntityBase>[tasks, notesEntity(db)],
      transport: FakeTransport(),
      options: SyncOptions(
        clock: TestClock(DateTime.utc(2026)),
        backoff: const FixedBackoff(Duration.zero),
        bootstrapChunkSize: 2,
      ),
      bootstrap: const UploadLocal(),
    );
    addTearDown(sync.dispose);

    final token = SyncCancelToken();
    tasks.onKeyCall = (call) {
      if (call == 0) token.cancel();
    };

    final report = await sync.bootstrap(cancel: token);

    // The task chunk commits, but the empty notes entity must not turn the
    // cancelled run into a finished one.
    expect(report.coalesced, 1);
    expect(await sync.schema.metaValue('bootstrap_done'), isNot('1'));
    expect(await sync.schema.metaValue('bootstrap_progress'), contains('"entity":"notes"'));

    // A later, uncancelled call resumes and completes the run.
    expect((await sync.bootstrap()).coalesced, 0, reason: 'notes has no rows');
    expect(await sync.schema.metaValue('bootstrap_done'), '1');
    expect(await sync.schema.metaValue('bootstrap_progress'), '');
    expect(await outboxSnapshot(db), hasLength(1));
  });

  test('SkipBootstrap honours cancellation before recording completion', () async {
    final rig = await TestRig.create(bootstrap: const SkipBootstrap());
    addTearDown(rig.dispose);

    final token = SyncCancelToken()..cancel();
    await rig.sync.bootstrap(cancel: token);

    expect(await rig.sync.schema.metaValue('bootstrap_done'), isNot('1'));

    // The next uncancelled call performs the policy.
    await rig.sync.bootstrap();
    expect(await rig.sync.schema.metaValue('bootstrap_done'), '1');
  });

  test('ServerWinsBootstrap honours cancellation before resetting cursors', () async {
    final rig = await TestRig.create(bootstrap: const ServerWinsBootstrap());
    addTearDown(rig.dispose);
    await rig.sync.journal.setCursor('tasks', const OpaqueCursor('42'));

    final token = SyncCancelToken()..cancel();
    await rig.sync.bootstrap(cancel: token);

    expect(await rig.sync.schema.metaValue('bootstrap_done'), isNot('1'));
    expect(
      await rig.sync.journal.cursorFor('tasks'),
      isA<OpaqueCursor>(),
      reason: 'a cancelled run must not reset pull cursors',
    );

    await rig.sync.bootstrap();
    expect(await rig.sync.journal.cursorFor('tasks'), isNull);
    expect(await rig.sync.schema.metaValue('bootstrap_done'), '1');
  });

  test('a chunk size below one still makes progress', () async {
    final harness = await _BootstrapHarness.create(rows: 2, chunkSize: 0);
    addTearDown(harness.dispose);

    expect((await harness.sync.bootstrap()).coalesced, 4);
    expect(await harness.sync.schema.metaValue('bootstrap_done'), '1');
  });

  test('progress for an unregistered entity restarts safely', () async {
    final harness = await _BootstrapHarness.create(rows: 2);
    addTearDown(harness.dispose);
    await harness.sync.schema.setMetaValue(
      'bootstrap_progress',
      '{"entity":"gone","after":null}',
    );

    final report = await harness.sync.bootstrap();

    // Every row is re-enqueued (coalescing makes it harmless) and the policy
    // still records completion.
    expect(report.coalesced, 4);
    expect(await harness.sync.schema.metaValue('bootstrap_done'), '1');
  });

  test('a malformed progress marker is ignored', () async {
    final harness = await _BootstrapHarness.create(rows: 2);
    addTearDown(harness.dispose);
    await harness.sync.schema.setMetaValue('bootstrap_progress', '{not json');

    expect((await harness.sync.bootstrap()).coalesced, 4);
    expect(await harness.sync.schema.metaValue('bootstrap_done'), '1');
  });

  test('purge resets bootstrap progress so a rerun re-uploads', () async {
    final harness = await _BootstrapHarness.create(rows: 5);
    addTearDown(harness.dispose);

    harness.tasks.failAtKeyCall = 4;
    await expectLater(harness.sync.bootstrap(), throwsStateError);
    expect(await harness.sync.schema.metaValue('bootstrap_progress'), isNotEmpty);

    await harness.sync.purge();
    expect(await harness.sync.schema.metaValue('bootstrap_progress'), '');
    expect(await harness.sync.schema.metaValue('bootstrap_done'), '0');
    expect(await outboxSnapshot(harness.db), isEmpty);

    harness.tasks.failAtKeyCall = null;
    // A fresh run must upload from the start, not resume past the discarded
    // chunks.
    final report = await harness.sync.bootstrap();
    expect(report.coalesced, 10);
    expect(await outboxSnapshot(harness.db), hasLength(10));
  });

  test('bootstrap is a no-op after it completes', () async {
    final harness = await _BootstrapHarness.create(rows: 3);
    addTearDown(harness.dispose);

    await harness.sync.bootstrap();
    final snapshot = await outboxSnapshot(harness.db);

    expect((await harness.sync.bootstrap()).coalesced, 0);
    expect(await outboxSnapshot(harness.db), snapshot);
  });

  test('user changes purge sync state when configured', () async {
    final session = _MutableSession('u1');
    addTearDown(session.close);
    final rig = await TestRig.create(session: session);
    addTearDown(rig.dispose);

    await rig.tasks.create(
      TasksCompanion.insert(
        id: 't1',
        title: 'x',
        updatedAt: rig.clock.now(),
      ),
    );
    expect((await rig.sync.diagnostics()).pending, 1);

    session.switchTo('u2');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect((await rig.sync.diagnostics()).pending, 0);
    // purge() does not delete local data unless asked to.
    expect(await rig.tasks.find('t1'), isNotNull);
  });

  test('user changes keep state when purging is disabled', () async {
    final session = _MutableSession('u1');
    addTearDown(session.close);
    final rig = await TestRig.create(
      session: session,
      options: SyncOptions(
        clock: TestClock(DateTime.utc(2026)),
        backoff: const FixedBackoff(Duration.zero),
        purgeOnUserChange: false,
      ),
    );
    addTearDown(rig.dispose);

    await rig.tasks.create(
      TasksCompanion.insert(
        id: 't1',
        title: 'x',
        updatedAt: rig.clock.now(),
      ),
    );
    session.switchTo('u2');
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect((await rig.sync.diagnostics()).pending, 1);
  });

  test('discardParked drops engine dead letters', () async {
    final rig = await TestRig.create(
      options: SyncOptions(
        clock: TestClock(DateTime.utc(2026)),
        backoff: const FixedBackoff(Duration.zero),
        maxAttempts: 1,
      ),
    );
    addTearDown(rig.dispose);

    await rig.tasks.create(
      TasksCompanion.insert(
        id: 't1',
        title: 'x',
        updatedAt: rig.clock.now(),
      ),
    );
    rig.server.rejectNext(1, const PermanentFailure('bad'));
    await rig.sync.drain();
    expect((await rig.sync.diagnostics()).parked, 1);

    expect(await rig.sync.discardParked(), 1);
    expect((await rig.sync.diagnostics()).parked, 0);
  });
}
