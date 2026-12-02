import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'package:universal_sync/testing.dart';
import 'package:universal_sync/universal_sync.dart';

import 'support/entities.dart';
import 'support/rig.dart';
import 'support/test_db.dart';

/// Recreates `tasks` with an outbound `ON DELETE CASCADE` to `parents`.
Future<void> _outboundCascade(TestDatabase db) async {
  await db.select(db.tasks).get(); // force Drift's createAll to run
  await db.customStatement('CREATE TABLE parents (id TEXT PRIMARY KEY)');
  await db.customStatement('DROP TABLE tasks');
  await db.customStatement(
    'CREATE TABLE tasks ('
    'id TEXT PRIMARY KEY NOT NULL, '
    'title TEXT NOT NULL, '
    'done INTEGER NOT NULL DEFAULT 0, '
    'user_id TEXT, '
    'updated_at INTEGER NOT NULL, '
    'parent_id TEXT REFERENCES parents(id) ON DELETE CASCADE)',
  );
}

/// Adds a non-synced `children` table that cascades into `tasks`.
Future<void> _inboundCascade(TestDatabase db) async {
  await db.select(db.tasks).get();
  await db.customStatement(
    'CREATE TABLE children ('
    'id TEXT PRIMARY KEY, '
    'task_id TEXT REFERENCES tasks(id) ON DELETE CASCADE)',
  );
}

/// Adds two distinct non-synced tables that both cascade into `tasks`.
Future<void> _twoInboundCascades(TestDatabase db) async {
  await db.select(db.tasks).get();
  await db.customStatement(
    'CREATE TABLE children ('
    'id TEXT PRIMARY KEY, '
    'task_id TEXT REFERENCES tasks(id) ON DELETE CASCADE)',
  );
  await db.customStatement(
    'CREATE TABLE attachments ('
    'id TEXT PRIMARY KEY, '
    'task_id TEXT REFERENCES tasks(id) ON DELETE CASCADE)',
  );
}

/// Adds a non-synced child that references `tasks` with different casing.
Future<void> _inboundCascadeDifferentCase(TestDatabase db) async {
  await db.select(db.tasks).get();
  // SQLite treats table names case-insensitively, so this cascade is real even
  // though the child spells the referenced table `Tasks`.
  await db.customStatement(
    'CREATE TABLE children ('
    'id TEXT PRIMARY KEY, '
    'task_id TEXT REFERENCES Tasks(id) ON DELETE CASCADE)',
  );
}

/// Counts `us_outbox` rows directly, independent of any engine instance.
Future<int> _outboxCount(TestDatabase db) async {
  final rows = await db.customSelect('SELECT COUNT(*) AS n FROM us_outbox').get();
  return rows.first.read<int>('n');
}

/// A session whose user id can be changed from a test.
final class _ControllableSession implements SyncSession {
  _ControllableSession(this._userId);

  final StreamController<String?> _changes = StreamController<String?>.broadcast();

  String? _userId;

  @override
  String? get userId => _userId;

  @override
  Stream<String?> get userIdChanges => _changes.stream;

  /// Whether anything is currently subscribed (mirrors `StreamController`).
  bool get hasListener => _changes.hasListener;

  /// Emits a new user id (or `null` on sign-out).
  void changeTo(String? userId) {
    _userId = userId;
    _changes.add(userId);
  }

  Future<void> close() => _changes.close();
}

/// A session that signs in a different user during `open()`'s async work.
///
/// The first [userId] read (the constructor, which captures `_lastUser`)
/// schedules a microtask that switches to [later]. That microtask runs while
/// `open()` is validating — after the constructor and before the listener
/// attaches — exactly like a real sign-in in that window. The broadcast
/// [userIdChanges] event is dropped (no listener yet); only re-reading
/// [userId] after attach can observe it.
final class _MidOpenSwitchSession implements SyncSession {
  _MidOpenSwitchSession(this._initial, this._later);

  final String _initial;
  final String _later;
  final StreamController<String?> _changes = StreamController<String?>.broadcast();

  String? _userId;
  bool _scheduled = false;

  @override
  String? get userId {
    if (!_scheduled) {
      _scheduled = true;
      _userId = _initial;
      scheduleMicrotask(() => _switchTo(_later));
    }
    return _userId;
  }

  void _switchTo(String? userId) {
    _userId = userId;
    _changes.add(userId);
  }

  @override
  Stream<String?> get userIdChanges => _changes.stream;

  Future<void> close() => _changes.close();
}

/// Wraps a transport and counts `close()` calls.
final class _CountingCloseTransport extends SyncTransport {
  _CountingCloseTransport(this._inner);

  final SyncTransport _inner;
  int closeCalls = 0;

  @override
  SyncTransportCapabilities get capabilities => _inner.capabilities;

  @override
  Future<PushOutcome> push(PushBatch batch) => _inner.push(batch);

  @override
  Future<PullPage> pull(PullPageRequest request) => _inner.pull(request);

  @override
  Future<void> close() async {
    closeCalls++;
    await _inner.close();
  }
}

///
/// The constructor reads [userId] once (capturing `_lastUser`). The next read
/// happens inside `_attachSession()`; throwing there exercises a failure in the
/// attach path after the listener is already subscribed.
final class _ThrowingUserIdSession implements SyncSession {
  _ThrowingUserIdSession(this._userId);

  final String? _userId;
  final StreamController<String?> _changes = StreamController<String?>.broadcast();
  int _reads = 0;

  @override
  String? get userId {
    _reads++;
    if (_reads >= 2) throw StateError('session not ready');
    return _userId;
  }

  @override
  Stream<String?> get userIdChanges => _changes.stream;

  bool get hasListener => _changes.hasListener;

  void changeTo(String? userId) => _changes.add(userId);

  Future<void> close() => _changes.close();
}

void main() {
  group('ON DELETE CASCADE detection at open()', () {
    test('warns when a synced table declares an outbound cascade', () async {
      final rig = await TestRig.create(prepare: _outboundCascade);
      addTearDown(rig.dispose);

      final openEvents = <SyncEvent>[];
      final sub = UniversalSync.openEvents.listen(openEvents.add);
      addTearDown(sub.cancel);

      // Warnings are buffered and replayed to the first events listener.
      final events = <SyncEvent>[];
      final eventsSub = rig.sync.events.listen(events.add);
      addTearDown(eventsSub.cancel);
      await Future<void>.delayed(Duration.zero);

      expect(rig.sync.schemaWarnings, hasLength(1));
      final warning = rig.sync.schemaWarnings.single;
      expect(warning, isA<SyncSchemaWarning>());
      expect(warning.table, 'tasks');
      expect(warning.referencedTable, 'parents');
      expect(warning.action, 'CASCADE');
      expect(warning.message, contains('bypass'));

      expect(
        events.whereType<SyncSchemaWarning>().map((e) => e.table),
        contains('tasks'),
      );
    });

    test('warns when another table cascades into a synced table', () async {
      final rig = await TestRig.create(prepare: _inboundCascade);
      addTearDown(rig.dispose);

      expect(rig.sync.schemaWarnings, hasLength(1));
      final warning = rig.sync.schemaWarnings.single;
      expect(warning.table, 'tasks');
      // The declaring child table must be identifiable, not collapsed into the
      // synced table itself.
      expect(warning.referencedTable, 'children');
      expect(warning.referencedTable, isNot(warning.table));
      expect(warning.message, contains('"tasks" cascades into "children"'));
      expect(warning.message, isNot(contains('"tasks" cascades into "tasks"')));

      final buffered = <SyncEvent>[];
      final sub = rig.sync.events.listen(buffered.add);
      addTearDown(sub.cancel);
      await Future<void>.delayed(Duration.zero);

      expect(buffered.whereType<SyncSchemaWarning>(), hasLength(1));
    });

    test('two child tables cascading into the same synced table stay distinct', () async {
      final rig = await TestRig.create(prepare: _twoInboundCascades);
      addTearDown(rig.dispose);

      final warnings = rig.sync.schemaWarnings;
      expect(warnings, hasLength(2));
      expect(warnings.every((w) => w.table == 'tasks'), isTrue);
      expect(
        warnings.map((w) => w.referencedTable).toSet(),
        {'children', 'attachments'},
      );
    });

    test('inbound cascade is detected despite different name casing', () async {
      final rig = await TestRig.create(prepare: _inboundCascadeDifferentCase);
      addTearDown(rig.dispose);

      expect(rig.sync.schemaWarnings, hasLength(1));
      final warning = rig.sync.schemaWarnings.single;
      // The entity is registered as `tasks`; report that spelling even though
      // the child wrote `Tasks`, so consumers keyed on entity.ref.table match.
      expect(warning.table, 'tasks');
      expect(warning.referencedTable, 'children');
    });

    test('open-time warnings are also replayed on instance events', () async {
      // A caller listening to both openEvents and the instance's events sees
      // each open-time warning twice; the doc comment says so explicitly.
      final openSeen = <SyncSchemaWarning>[];
      final openSub = UniversalSync.openEvents
          .where((e) => e is SyncSchemaWarning)
          .cast<SyncSchemaWarning>()
          .listen(openSeen.add);
      addTearDown(openSub.cancel);

      final rig = await TestRig.create(prepare: _outboundCascade);
      addTearDown(rig.dispose);

      final instanceSeen = <SyncSchemaWarning>[];
      final instanceSub = rig.sync.events
          .where((e) => e is SyncSchemaWarning)
          .cast<SyncSchemaWarning>()
          .listen(instanceSeen.add);
      addTearDown(instanceSub.cancel);
      await Future<void>.delayed(Duration.zero);

      expect(openSeen, hasLength(1));
      expect(instanceSeen, hasLength(1));
      expect(openSeen.single.table, instanceSeen.single.table);
    });

    test('a table without cascades produces no warning', () async {
      final rig = await TestRig.create();
      addTearDown(rig.dispose);

      expect(rig.sync.schemaWarnings, isEmpty);

      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);
      await Future<void>.delayed(Duration.zero);

      expect(events.whereType<SyncSchemaWarning>(), isEmpty);
    });

    test('detection still reports the declared action when foreign keys are off', () async {
      // Drift leaves PRAGMA foreign_keys off by default; the catalog still
      // reports the declared action, so the advisory warning still fires.
      final rig = await TestRig.create(prepare: _outboundCascade);
      addTearDown(rig.dispose);
      final enabled = await rig.sync.schema.foreignKeysEnabled();
      expect(enabled, isFalse);
      expect(rig.sync.schemaWarnings, isNotEmpty);
    });

    test('ForeignKeyRef exposes the parsed pragma row', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await _outboundCascade(db);
      final schema = await SyncSchema.install(db);

      final refs = await schema.foreignKeysOf('tasks');
      final ref = refs.single;
      expect(ref.referencedTable, 'parents');
      expect(ref.fromColumn, 'parent_id');
      expect(ref.toColumn, 'id');
      expect(ref.onDelete, 'CASCADE');
      expect(ref.cascadesOnDelete, isTrue);
      expect(ref.toString(), contains('CASCADE'));

      // A table with no foreign keys yields an empty list, not an error.
      expect(await schema.foreignKeysOf('parents'), isEmpty);
    });

    test('quoteIdentifier doubles embedded quotes', () {
      expect(quoteIdentifier('tasks'), '"tasks"');
      expect(quoteIdentifier('weird name'), '"weird name"');
      expect(quoteIdentifier('a"b'), '"a""b"');
    });

    test('pragma scans survive table names with spaces and reserved words', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db.select(db.tasks).get();
      // A quoted, space-containing name plus a reserved word would break an
      // unquoted PRAGMA argument.
      await db.customStatement('CREATE TABLE "order items"(id TEXT PRIMARY KEY)');
      await db.customStatement('CREATE TABLE "group"(id TEXT PRIMARY KEY)');
      await db.customStatement(
        'CREATE TABLE "order items detail"('
        'id TEXT PRIMARY KEY, '
        'item_id TEXT REFERENCES "order items"(id) ON DELETE CASCADE, '
        'task_id TEXT REFERENCES tasks(id) ON DELETE CASCADE)',
      );
      final schema = await SyncSchema.install(db);

      final refs = await schema.foreignKeysOf('order items detail');
      expect(refs.where((r) => r.cascadesOnDelete), hasLength(2));
      expect(await schema.foreignKeysOf('order items'), isEmpty);
    });
  });

  group('schema-failure observability at open()', () {
    test('a column mismatch emits an event and status before throwing', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final normal = tasksEntity(db);
      final broken = SyncEntity<Tasks, Task, String>(
        table: db.tasks,
        keyColumns: const ['id'],
        keyOf: normal.keyOf,
        whereKey: normal.whereKey,
        encode: normal.encode,
        decode: normal.decode,
        keyParts: normal.keyParts,
        keyFromParts: normal.keyFromParts,
        expectedColumns: const ['not_a_column'],
      );

      final events = <SyncEvent>[];
      final statuses = <SyncStatus>[];
      final eventSub = UniversalSync.openEvents.listen(events.add);
      final statusSub = UniversalSync.openStatus.listen(statuses.add);
      addTearDown(eventSub.cancel);
      addTearDown(statusSub.cancel);

      await expectLater(
        UniversalSync.open<TestDatabase>(
          database: db,
          entities: <SyncEntityBase>[broken],
          transport: FakeTransport(),
        ),
        throwsA(isA<SyncSchemaMismatch>()),
      );
      // Broadcast delivery is asynchronous; let the queues drain.
      await Future<void>.delayed(Duration.zero);

      final mismatch = events.whereType<SyncSchemaMismatchEvent>().single;
      expect(mismatch.message, contains('not_a_column'));
      expect(statuses, contains(SyncStatus.schemaError));
    });

    test('a package-table mismatch is observable and still throws', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      // Install, then drop a non-indexed column the way a conflicting migration
      // would. Install's CREATE ... IF NOT EXISTS is a no-op, so the next step
      // is the column validation that open() runs.
      await db.select(db.tasks).get();
      await SyncSchema.install(db, validate: false);
      await db.customStatement('ALTER TABLE us_outbox DROP COLUMN leased_by');

      final events = <SyncEvent>[];
      final sub = UniversalSync.openEvents.listen(events.add);
      addTearDown(sub.cancel);

      await expectLater(
        UniversalSync.open<TestDatabase>(
          database: db,
          entities: <SyncEntityBase>[tasksEntity(db)],
          transport: FakeTransport(),
        ),
        throwsA(isA<SyncSchemaMismatch>()),
      );
      await Future<void>.delayed(Duration.zero);

      expect(events.whereType<SyncSchemaMismatchEvent>(), isNotEmpty);
    });

    test('a successful open does not report schemaError', () async {
      final statuses = <SyncStatus>[];
      final sub = UniversalSync.openStatus.listen(statuses.add);
      addTearDown(sub.cancel);

      final rig = await TestRig.create();
      addTearDown(rig.dispose);

      await Future<void>.delayed(Duration.zero);
      expect(rig.sync.status, SyncStatus.idle);
      expect(statuses, isNot(contains(SyncStatus.schemaError)));
    });

    test('a successful open emits idle on openStatus', () async {
      final statuses = <SyncStatus>[];
      final sub = UniversalSync.openStatus.listen(statuses.add);
      addTearDown(sub.cancel);

      final rig = await TestRig.create();
      addTearDown(rig.dispose);

      await Future<void>.delayed(Duration.zero);
      // A startup subscriber sees recovery, not just failure.
      expect(statuses, contains(SyncStatus.idle));
    });

    test('a failed open leaves no session listener and never purges state', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final session = _ControllableSession('alice');
      addTearDown(session.close);

      // Seed durable sync state: one pending outbox row.
      await db.select(db.tasks).get();
      await db
          .into(db.tasks)
          .insert(
            TasksCompanion.insert(
              id: 't1',
              title: 'v1',
              updatedAt: DateTime.utc(2026),
              userId: const Value('alice'),
            ),
          );
      final seed = await UniversalSync.open<TestDatabase>(
        database: db,
        entities: <SyncEntityBase>[tasksEntity(db)],
        transport: FakeTransport(),
        session: session,
        options: SyncOptions(
          clock: TestClock(DateTime.utc(2026)),
          purgeOnUserChange: false,
        ),
      );
      await seed
          .table(tasksEntity(db))
          .create(
            TasksCompanion.insert(id: 't2', title: 'v2', updatedAt: DateTime.utc(2026)),
          );
      await seed.dispose();
      expect(await _outboxCount(db), 1);

      // A failed open must not attach a session listener.
      final normal = tasksEntity(db);
      final broken = SyncEntity<Tasks, Task, String>(
        table: db.tasks,
        keyColumns: const ['id'],
        keyOf: normal.keyOf,
        whereKey: normal.whereKey,
        encode: normal.encode,
        decode: normal.decode,
        keyParts: normal.keyParts,
        keyFromParts: normal.keyFromParts,
        expectedColumns: const ['not_a_column'],
      );
      await expectLater(
        UniversalSync.open<TestDatabase>(
          database: db,
          entities: <SyncEntityBase>[broken],
          transport: FakeTransport(),
          session: session,
          options: SyncOptions(clock: TestClock(DateTime.utc(2026))),
        ),
        throwsA(isA<SyncSchemaMismatch>()),
      );

      // The failed open must never have subscribed to the session stream.
      expect(session.hasListener, isFalse);

      // Switching users afterwards must not purge through the orphaned engine.
      session.changeTo('bob');
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(await _outboxCount(db), 1);
    });

    test('a successful open still purges on user change', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final session = _ControllableSession('alice');
      addTearDown(session.close);
      final sync = await UniversalSync.open<TestDatabase>(
        database: db,
        entities: <SyncEntityBase>[tasksEntity(db)],
        transport: FakeTransport(),
        session: session,
        options: SyncOptions(
          clock: TestClock(DateTime.utc(2026)),
          autoDrain: false,
        ),
      );
      addTearDown(sync.dispose);

      await sync
          .table(tasksEntity(db))
          .create(
            TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: DateTime.utc(2026)),
          );
      expect(await _outboxCount(db), 1);

      session.changeTo('bob');
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(await _outboxCount(db), 0);
    });

    test('a user change during open() is not dropped', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      // Seed a durable pending outbox row owned by `alice` before the switch.
      await db.select(db.tasks).get();
      final seed = await UniversalSync.open<TestDatabase>(
        database: db,
        entities: <SyncEntityBase>[tasksEntity(db)],
        transport: FakeTransport(),
        session: _ControllableSession('alice'),
        options: SyncOptions(
          clock: TestClock(DateTime.utc(2026)),
          purgeOnUserChange: false,
        ),
      );
      await seed
          .table(tasksEntity(db))
          .create(
            TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: DateTime.utc(2026)),
          );
      await seed.dispose();
      expect(await _outboxCount(db), 1);

      // While open() validates, the session switches alice -> bob. The
      // broadcast event has no listener yet; only re-reading session.userId
      // after attach observes it.
      final session = _MidOpenSwitchSession('alice', 'bob');
      addTearDown(session.close);
      final sync = await UniversalSync.open<TestDatabase>(
        database: db,
        entities: <SyncEntityBase>[tasksEntity(db)],
        transport: FakeTransport(),
        session: session,
        options: SyncOptions(
          clock: TestClock(DateTime.utc(2026)),
          autoDrain: false,
        ),
      );
      addTearDown(sync.dispose);

      expect(session.userId, 'bob');
      // The change was reconciled: alice's pending write is purged, not
      // queued for push under bob's session.
      expect(await _outboxCount(db), 0);
    });

    test('a user change during open() is ignored when purging is disabled', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      await db.select(db.tasks).get();
      final seed = await UniversalSync.open<TestDatabase>(
        database: db,
        entities: <SyncEntityBase>[tasksEntity(db)],
        transport: FakeTransport(),
        session: _ControllableSession('alice'),
        options: SyncOptions(
          clock: TestClock(DateTime.utc(2026)),
          purgeOnUserChange: false,
        ),
      );
      await seed
          .table(tasksEntity(db))
          .create(
            TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: DateTime.utc(2026)),
          );
      await seed.dispose();
      expect(await _outboxCount(db), 1);

      final session = _MidOpenSwitchSession('alice', 'bob');
      addTearDown(session.close);
      final sync = await UniversalSync.open<TestDatabase>(
        database: db,
        entities: <SyncEntityBase>[tasksEntity(db)],
        transport: FakeTransport(),
        session: session,
        options: SyncOptions(
          clock: TestClock(DateTime.utc(2026)),
          autoDrain: false,
          purgeOnUserChange: false,
        ),
      );
      addTearDown(sync.dispose);

      expect(session.userId, 'bob');
      expect(await _outboxCount(db), 1);
    });

    test('a failure while attaching the session tears the instance down', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);

      // Seed a durable pending outbox row that an orphan would otherwise purge.
      await db.select(db.tasks).get();
      final seed = await UniversalSync.open<TestDatabase>(
        database: db,
        entities: <SyncEntityBase>[tasksEntity(db)],
        transport: FakeTransport(),
        session: _ControllableSession('alice'),
        options: SyncOptions(
          clock: TestClock(DateTime.utc(2026)),
          purgeOnUserChange: false,
        ),
      );
      await seed
          .table(tasksEntity(db))
          .create(
            TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: DateTime.utc(2026)),
          );
      await seed.dispose();
      expect(await _outboxCount(db), 1);

      // `userId` throws on the second read, which happens inside _attachSession
      // after the listener is subscribed.
      final session = _ThrowingUserIdSession('alice');
      addTearDown(session.close);
      await expectLater(
        UniversalSync.open<TestDatabase>(
          database: db,
          entities: <SyncEntityBase>[tasksEntity(db)],
          transport: FakeTransport(),
          session: session,
        ),
        throwsA(isA<StateError>()),
      );

      // The failed open must have torn the instance down: no live listener.
      expect(session.hasListener, isFalse);

      // A later user change must not purge through an orphaned engine.
      session.changeTo('bob');
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(await _outboxCount(db), 1);
    });

    test('dispose is idempotent', () async {
      final db = TestDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final counting = _CountingCloseTransport(FakeTransport());
      final sync = await UniversalSync.open<TestDatabase>(
        database: db,
        entities: <SyncEntityBase>[tasksEntity(db)],
        transport: counting,
        session: _ControllableSession('alice'),
        options: SyncOptions(clock: TestClock(DateTime.utc(2026))),
      );

      await sync.dispose();
      await sync.dispose();

      // A second dispose must not close the transport (or release leases) again.
      expect(counting.closeCalls, 1);
    });
  });

  group('emitPayloads', () {
    SyncOptions payloadOptions(TestClock clock, {required bool emit}) => SyncOptions(
      clock: clock,
      backoff: const FixedBackoff(Duration.zero),
      autoDrain: false,
      pullPageSize: 2,
      emitPayloads: emit,
    );

    test('payloads are omitted by default', () async {
      final rig = await TestRig.create();
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      await rig.tasks.patch('t1', TasksCompanion(title: const Value('v2')));
      await rig.sync.drain();
      await Future<void>.delayed(Duration.zero);

      final pushed = events.whereType<ChangePushed>().single;
      expect(pushed.payload, isNull);
      final coalesced = events.whereType<ChangeCoalesced>().single;
      expect(coalesced.payload, isNull);
    });

    test('ChangePushed carries the pushed row when enabled', () async {
      final clock = TestClock(DateTime.utc(2026));
      final rig = await TestRig.create(
        options: payloadOptions(clock, emit: true),
      );
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      await rig.sync.drain();
      await Future<void>.delayed(Duration.zero);

      final pushed = events.whereType<ChangePushed>().single;
      expect(pushed.payload, isNotNull);
      expect(pushed.payload!['id'], 't1');
      expect(pushed.payload!['title'], 'v1');
    });

    test('ChangeCoalesced carries the merged delta when enabled', () async {
      final clock = TestClock(DateTime.utc(2026));
      final rig = await TestRig.create(
        options: payloadOptions(clock, emit: true),
      );
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      await rig.tasks.patch('t1', TasksCompanion(title: const Value('v2')));
      await Future<void>.delayed(Duration.zero);

      final coalesced = events.whereType<ChangeCoalesced>().single;
      expect(coalesced.payload, isNotNull);
      expect(coalesced.payload!['title'], 'v2');
    });

    test('a coalesced delta merged into a delete carries no payload', () async {
      // markDirty(delete) queues a delete without removing the local row, so a
      // following patch coalesces an update into that pending delete. The
      // merged entry is a delete (no stored row), so the event must not report
      // the incoming delta even with emitPayloads on.
      final clock = TestClock(DateTime.utc(2026));
      final rig = await TestRig.create(
        options: payloadOptions(clock, emit: true),
      );
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      await rig.tasks.markDirty('t1', kind: SyncChangeKind.delete);
      await rig.tasks.patch('t1', TasksCompanion(title: const Value('v2')));
      await Future<void>.delayed(Duration.zero);

      // The last coalesce is the update merging into the pending delete.
      final coalesced = events.whereType<ChangeCoalesced>().last;
      expect(coalesced.kind, SyncChangeKind.delete);
      expect(coalesced.payload, isNull);

      // The stored outbox row is a delete with no row/delta JSON.
      final entries = await rig.sync.journal.entriesForKey('tasks', ['t1']);
      expect(entries.single.kind, SyncChangeKind.delete);
      expect(entries.single.row, isNull);
      expect(entries.single.delta, isNull);
    });

    test('ChangeCoalesced reports the effective kind (upsert/update)', () async {
      final clock = TestClock(DateTime.utc(2026));
      final rig = await TestRig.create(
        options: payloadOptions(clock, emit: true),
      );
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      // create() -> upsert; patch() -> update merged into the upsert.
      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      await rig.tasks.patch('t1', TasksCompanion(title: const Value('v2')));
      await Future<void>.delayed(Duration.zero);

      // The event reports the merged kind (upsert), not the requested update.
      final coalesced = events.whereType<ChangeCoalesced>().single;
      expect(coalesced.kind, SyncChangeKind.upsert);
      expect(coalesced.payload, isNotNull);
    });

    test('an update coalesced into a later delete reports delete', () async {
      final clock = TestClock(DateTime.utc(2026));
      final rig = await TestRig.create(
        options: payloadOptions(clock, emit: true),
      );
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      // create() -> upsert; patch() -> update; remove() -> delete that
      // supersedes the pending update. The final coalesce is the delete.
      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      await rig.tasks.patch('t1', TasksCompanion(title: const Value('v2')));
      await rig.tasks.remove('t1');
      await Future<void>.delayed(Duration.zero);

      final coalesced = events.whereType<ChangeCoalesced>().last;
      expect(coalesced.kind, SyncChangeKind.delete);
      expect(coalesced.payload, isNull);

      final entry = (await rig.sync.journal.entriesForKey('tasks', ['t1'])).single;
      expect(entry.kind, SyncChangeKind.delete);
    });

    test('ChangeParked carries the parked row when enabled', () async {
      final clock = TestClock(DateTime.utc(2026));
      final rig = await TestRig.create(
        options: SyncOptions(
          clock: clock,
          backoff: const FixedBackoff(Duration.zero),
          autoDrain: false,
          pullPageSize: 2,
          emitPayloads: true,
          maxAttempts: 1,
        ),
      );
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      rig.server.rejectNext(1, const PermanentFailure('nope'));
      await rig.sync.drain();
      await Future<void>.delayed(Duration.zero);

      final parked = events.whereType<ChangeParked>().single;
      expect(parked.payload, isNotNull);
      expect(parked.payload!['id'], 't1');
      expect(parked.payload!['title'], 'v1');
    });

    test('ChangeCancelled carries no payload (no row exists to attach)', () async {
      final clock = TestClock(DateTime.utc(2026));
      final rig = await TestRig.create(
        options: SyncOptions(
          clock: clock,
          backoff: const FixedBackoff(Duration.zero),
          autoDrain: false,
          pullPageSize: 2,
          emitPayloads: true,
          cancelUnsyncedCreateThenDelete: true,
        ),
      );
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      await rig.tasks.remove('t1');
      await Future<void>.delayed(Duration.zero);

      expect(events.whereType<ChangeCancelled>(), hasLength(1));
    });

    test('ChangeParked omits the payload by default', () async {
      final rig = await TestRig.create(
        options: SyncOptions(
          clock: TestClock(DateTime.utc(2026)),
          backoff: const FixedBackoff(Duration.zero),
          autoDrain: false,
          pullPageSize: 2,
          maxAttempts: 1,
        ),
      );
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      rig.server.rejectNext(1, const PermanentFailure('nope'));
      await rig.sync.drain();
      await Future<void>.delayed(Duration.zero);

      expect(events.whereType<ChangeParked>().single.payload, isNull);
    });

    test('a delete ChangePushed carries no payload even when enabled', () async {
      final rig = await TestRig.create(
        options: SyncOptions(
          clock: TestClock(DateTime.utc(2026)),
          backoff: const FixedBackoff(Duration.zero),
          autoDrain: false,
          pullPageSize: 2,
          emitPayloads: true,
        ),
      );
      addTearDown(rig.dispose);
      final events = <SyncEvent>[];
      final sub = rig.sync.events.listen(events.add);
      addTearDown(sub.cancel);

      await rig.tasks.create(
        TasksCompanion.insert(id: 't1', title: 'v1', updatedAt: rig.clock.now()),
      );
      await rig.tasks.remove('t1');
      await rig.sync.drain();
      await Future<void>.delayed(Duration.zero);

      // A delete has no row, so its payload is null even with emitPayloads on.
      final pushed = events.whereType<ChangePushed>().single;
      expect(pushed.kind, SyncChangeKind.delete);
      expect(pushed.payload, isNull);
    });
  });
}
