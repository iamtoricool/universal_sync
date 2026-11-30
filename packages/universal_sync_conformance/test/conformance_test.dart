import 'package:test/test.dart';
import 'package:universal_sync/testing.dart';
import 'package:universal_sync/universal_sync.dart';
import 'package:universal_sync_conformance/universal_sync_conformance.dart';

/// String primary key, server-managed `updated_at`: exercises
/// `serverTimestamps`, tombstones and idempotency.
const _tasks = ConformanceEntity(
  ref: SyncEntityRef(
    table: 'tasks',
    primaryKey: ['id'],
    updatedAtColumn: 'updated_at',
    serverManagedColumns: {'updated_at'},
  ),
  // `updated_at` is omitted on purpose: the server owns it.
  row: {'id': 'task-placeholder', 'title': 'Write tests', 'done': false},
  delta: {'title': 'Write conformance tests'},
);

/// Integer primary key, no server-managed columns.
const _notes = ConformanceEntity(
  ref: SyncEntityRef(table: 'notes', primaryKey: ['id']),
  row: {'id': 0, 'body': 'hello', 'priority': 2},
  delta: {'body': 'updated body'},
);

const _entities = [_tasks, _notes];

/// Drops the last ack of every push: violates ack completeness.
final class _DroppingAckTransport extends SyncTransport {
  final FakeTransport _inner = FakeTransport();

  @override
  SyncTransportCapabilities get capabilities => _inner.capabilities;

  @override
  Future<PushOutcome> push(PushBatch batch) async {
    final acks = (await _inner.push(batch)).acks;
    if (acks.length < 2) return PushOutcome(acks);
    return PushOutcome(acks.sublist(0, acks.length - 1));
  }

  @override
  Future<PullPage> pull(PullPageRequest request) => _inner.pull(request);

  @override
  Future<void> close() => _inner.close();
}

/// Always claims more pages but never supplies a cursor.
final class _BrokenPaginationTransport extends SyncTransport {
  final FakeTransport _inner = FakeTransport();

  @override
  SyncTransportCapabilities get capabilities => _inner.capabilities;

  @override
  Future<PushOutcome> push(PushBatch batch) => _inner.push(batch);

  @override
  Future<PullPage> pull(PullPageRequest request) async {
    final page = await _inner.pull(request);
    return PullPage(rows: page.rows, deletedKeys: page.deletedKeys, nextCursor: null, hasMore: true);
  }

  @override
  Future<void> close() => _inner.close();
}

/// Wraps [FakeTransport] but advertises `atomicMultiEntity`, so the
/// capability-gated `pushMany` case runs instead of skipping.
final class _AtomicTransport extends SyncTransport {
  final FakeTransport _inner = FakeTransport();

  @override
  SyncTransportCapabilities get capabilities => const SyncTransportCapabilities(
    serverTimestamps: true,
    tombstones: true,
    idempotency: true,
    atomicMultiEntity: true,
    deliveryCertainty: true,
  );

  @override
  Future<PushOutcome> push(PushBatch batch) => _inner.push(batch);

  @override
  Future<Map<SyncEntityRef, PushOutcome>> pushMany(List<PushBatch> batches) => _inner.pushMany(batches);

  @override
  Future<PullPage> pull(PullPageRequest request) => _inner.pull(request);

  @override
  Future<void> close() => _inner.close();
}

/// Minimal transport used only to inspect skip decisions.
final class _MinimalTransport extends SyncTransport {
  @override
  SyncTransportCapabilities get capabilities => const SyncTransportCapabilities();

  @override
  Future<PushOutcome> push(PushBatch batch) async => PushOutcome.appliedAll([
    for (final change in batch.changes) change.sequence,
  ]);

  @override
  Future<PullPage> pull(PullPageRequest request) async => const PullPage.empty();
}

ConformanceCase _caseByName(
  String name, {
  SyncTransport Function() createTransport = FakeTransport.new,
}) => transportContractCases(
  createTransport: createTransport,
  entities: _entities,
).singleWhere((contractCase) => contractCase.name == name);

void main() {
  // The reference implementation must pass every case it advertises.
  runTransportContractSuite(
    createTransport: FakeTransport.new,
    entities: _entities,
  );

  group('suite catches violations', () {
    test('a dropped ack fails the ack-completeness case', () async {
      final contractCase = _caseByName(
        'push returns exactly one ack per change',
        createTransport: _DroppingAckTransport.new,
      );
      final transport = _DroppingAckTransport();
      final context = ConformanceCaseContext(
        transport: transport,
        entity: _tasks,
        entityIndex: 0,
      );

      await expectLater(
        () => contractCase.run(context),
        throwsA(isA<TestFailure>()),
      );
      await transport.close();
    });

    test('hasMore without a cursor fails the pagination case', () async {
      final contractCase = _caseByName(
        'pull paginates without skipping or duplicating',
        createTransport: _BrokenPaginationTransport.new,
      );
      final transport = _BrokenPaginationTransport();
      final context = ConformanceCaseContext(
        transport: transport,
        entity: _tasks,
        entityIndex: 0,
      );

      await expectLater(
        () => contractCase.run(context),
        throwsA(isA<TestFailure>()),
      );
      await transport.close();
    });
  });

  group('capability gating', () {
    test('pushMany runs when atomicMultiEntity is advertised', () async {
      final contractCase = _caseByName(
        'pushMany matches push',
        createTransport: _AtomicTransport.new,
      );
      final transport = _AtomicTransport();
      final context = ConformanceCaseContext(
        transport: transport,
        entity: _tasks,
        entityIndex: 0,
      );

      expect(contractCase.skipReason!(transport.capabilities), isNull);
      await contractCase.run(context);
      await transport.close();
    });

    test('idempotency is skipped when not advertised', () {
      final contractCase = _caseByName(
        'idempotency replay does not duplicate',
        createTransport: _MinimalTransport.new,
      );
      expect(contractCase.skipReason!(const SyncTransportCapabilities()), contains('idempotency'));
    });
  });

  test('the case matrix is stable', () {
    final names = [
      for (final c in transportContractCases(createTransport: FakeTransport.new, entities: _entities)) c.name,
    ];
    expect(names, [
      'push returns exactly one ack per change',
      'upsert is idempotent and last write wins',
      'update merges the delta',
      'update of a missing row is acknowledged, never thrown',
      'delete of a missing row is applied',
      'delete removes the row and reports it in pull',
      'pull returns full rows',
      'pull paginates without skipping or duplicating',
      'applied ack echoes serverRow for server-managed columns',
      'idempotency replay does not duplicate',
      'pushMany matches push',
      'close is idempotent',
    ]);
    expect(_caseByName('close is idempotent').name, 'close is idempotent');
  });
}
