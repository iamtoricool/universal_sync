import 'package:drift/drift.dart' show Value;
import 'package:test/test.dart';
import 'package:universal_sync/testing.dart';
import 'package:universal_sync/universal_sync.dart';

import 'support/rig.dart';
import 'support/test_db.dart';

/// Wraps a [FakeTransport] to advertise chosen capabilities, script pull pages
/// and count the transport calls the engine makes.
final class _CapabilityTransport extends SyncTransport {
  _CapabilityTransport(
    this.inner,
    this.capabilities, {
    this.pullPage,
  });

  final SyncTransport inner;

  @override
  final SyncTransportCapabilities capabilities;

  final Future<PullPage> Function(PullPageRequest request)? pullPage;

  int pushCalls = 0;
  int pullCalls = 0;
  int pushManyCalls = 0;

  @override
  Future<PushOutcome> push(PushBatch batch) {
    pushCalls++;
    return inner.push(batch);
  }

  @override
  Future<PullPage> pull(PullPageRequest request) {
    pullCalls++;
    final scripted = pullPage;
    return scripted == null ? inner.pull(request) : scripted(request);
  }

  @override
  Future<Map<SyncEntityRef, PushOutcome>> pushMany(List<PushBatch> batches) {
    pushManyCalls++;
    return super.pushMany(batches);
  }
}

/// Capabilities for an adapter that can do everything the fake can except the
/// feature under test.
SyncTransportCapabilities _caps({
  bool deliveryCertainty = true,
  bool atomicMultiEntity = false,
  Set<CursorKind> cursors = const {CursorKind.opaque, CursorKind.keyset},
}) => SyncTransportCapabilities(
  serverTimestamps: true,
  tombstones: true,
  idempotency: true,
  deliveryCertainty: deliveryCertainty,
  atomicMultiEntity: atomicMultiEntity,
  cursors: cursors,
);

void main() {
  group('deliveryCertainty capability', () {
    test('notSent is not trusted when the capability is absent', () async {
      final fake = FakeTransport();
      final transport = _CapabilityTransport(fake, _caps(deliveryCertainty: false));
      final rig = await TestRig.create(server: fake, transport: transport);
      addTearDown(rig.dispose);

      await rig.tasks.create(
        TasksCompanion.insert(
          id: 't1',
          title: 'v1',
          updatedAt: rig.clock.now(),
        ),
      );
      fake.failNextPush(
        const TransientFailure(
          'offline',
          certainty: DeliveryCertainty.notSent,
        ),
      );

      await rig.sync.drain();
      expect((await rig.sync.diagnostics()).pending, 1);

      // The adapter claims notSent, but it never advertised the capability, so
      // the engine took the conservative maybeApplied path. A later patch must
      // therefore NOT coalesce into the frozen row.
      await rig.tasks.patch('t1', TasksCompanion(title: const Value('v2')));
      expect((await rig.sync.diagnostics()).pending, 2);

      final entries = await rig.sync.journal.entriesForKey('tasks', ['t1']);
      expect(entries, hasLength(2));
      final failed = entries.last;
      expect(failed.deliveredMaybe, isTrue);
      expect(failed.kind, SyncChangeKind.upsert);
      expect(failed.row?['title'], 'v1');

      // Replay is as-is: the frozen v1 upsert goes first, then the v2 patch.
      await rig.sync.drain();
      expect(fake.pushedSequences, hasLength(2));
      expect(fake.pushedSequences.first, lessThan(fake.pushedSequences[1]));
      expect(fake.rowsFor('tasks').single['title'], 'v2');
      expect((await rig.sync.diagnostics()).pending, 0);
    });

    test('notSent coalesces when the capability is advertised', () async {
      final fake = FakeTransport();
      final transport = _CapabilityTransport(fake, _caps(deliveryCertainty: true));
      final rig = await TestRig.create(server: fake, transport: transport);
      addTearDown(rig.dispose);

      await rig.tasks.create(
        TasksCompanion.insert(
          id: 't1',
          title: 'v1',
          updatedAt: rig.clock.now(),
        ),
      );
      fake.failNextPush(
        const TransientFailure(
          'offline',
          certainty: DeliveryCertainty.notSent,
        ),
      );

      await rig.sync.drain();
      expect((await rig.sync.diagnostics()).pending, 1);

      await rig.tasks.patch('t1', TasksCompanion(title: const Value('v2')));
      expect((await rig.sync.diagnostics()).pending, 1);

      await rig.sync.drain();
      expect(fake.pushedSequences, hasLength(1));
      expect(fake.rowsFor('tasks').single['title'], 'v2');
    });

    test('a notSent ack rejection is not trusted without the capability', () async {
      final fake = FakeTransport();
      final transport = _CapabilityTransport(fake, _caps(deliveryCertainty: false));
      final rig = await TestRig.create(server: fake, transport: transport);
      addTearDown(rig.dispose);

      await rig.tasks.create(
        TasksCompanion.insert(
          id: 't1',
          title: 'v1',
          updatedAt: rig.clock.now(),
        ),
      );
      fake.rejectNext(
        1,
        const TransientFailure(
          'offline',
          certainty: DeliveryCertainty.notSent,
        ),
      );

      await rig.sync.drain();
      await rig.tasks.patch('t1', TasksCompanion(title: const Value('v2')));

      expect((await rig.sync.diagnostics()).pending, 2);
    });
  });

  group('cursor capability', () {
    test('a returned cursor kind the transport does not advertise stops the pull', () async {
      final fake = FakeTransport();
      var page = 0;
      final transport = _CapabilityTransport(
        fake,
        _caps(cursors: const {CursorKind.opaque}),
        pullPage: (_) async {
          page++;
          if (page == 1) {
            return PullPage(
              rows: [taskRow('t1', 'one')],
              deletedKeys: const [],
              nextCursor: const OpaqueCursor('1'),
              hasMore: true,
            );
          }
          return PullPage(
            rows: [taskRow('t2', 'two')],
            deletedKeys: const [],
            nextCursor: KeysetCursor(updatedAt: DateTime.utc(2024), key: const ['t2']),
            hasMore: false,
          );
        },
      );
      final rig = await TestRig.create(server: fake, transport: transport);
      addTearDown(rig.dispose);

      final violation = rig.sync.events
          .where((e) => e is TransportContractViolation)
          .cast<TransportContractViolation>()
          .first;
      final report = await rig.sync.pull();
      final event = await violation;

      expect(event.message, contains('tasks'));
      expect(event.message, contains('keyset'));
      expect(event.message, contains('opaque'));
      expect(page, 2);
      expect(report.pulled, 1);
      expect(await rig.tasks.find('t1'), isNotNull);
      // The second page was not applied and its cursor was not persisted.
      expect(await rig.tasks.find('t2'), isNull);
      expect(await rig.sync.journal.cursorFor('tasks'), const OpaqueCursor('1'));
      expect(rig.sync.status, SyncStatus.idle);
    });

    test('a stored journal cursor of an unsupported kind is never sent', () async {
      final fake = FakeTransport();
      final transport = _CapabilityTransport(
        fake,
        _caps(cursors: const {CursorKind.opaque}),
        pullPage: (_) async => fail('pull must not be called for an unsupported stored cursor'),
      );
      final rig = await TestRig.create(server: fake, transport: transport);
      addTearDown(rig.dispose);

      await rig.sync.journal.setCursor(
        'tasks',
        KeysetCursor(updatedAt: DateTime.utc(2024), key: const ['t1']),
      );

      final violations = <TransportContractViolation>[];
      final sub = rig.sync.events
          .where((e) => e is TransportContractViolation)
          .cast<TransportContractViolation>()
          .listen(violations.add);
      addTearDown(sub.cancel);

      final report = await rig.sync.pull();
      final second = await rig.sync.pull();
      await Future<void>.delayed(Duration.zero);

      expect(report.pulled, 0);
      expect(second.pulled, 0);
      expect(violations, hasLength(2));
      expect(violations.first.message, contains('tasks'));
      expect(violations.first.message, contains('keyset'));
      expect(violations.first.message, contains('opaque'));
      expect(transport.pullCalls, 0);
      expect(rig.sync.status, SyncStatus.idle);
    });
  });

  group('atomicMultiEntity capability', () {
    test('advertising atomicMultiEntity changes nothing in the drain path', () async {
      final fake = FakeTransport();
      final transport = _CapabilityTransport(fake, _caps(atomicMultiEntity: true));
      final rig = await TestRig.create(server: fake, transport: transport);
      addTearDown(rig.dispose);

      await rig.tasks.create(
        TasksCompanion.insert(
          id: 't1',
          title: 'v1',
          updatedAt: rig.clock.now(),
        ),
      );

      final report = await rig.sync.drain();

      expect(report.pushed, 1);
      expect(transport.pushCalls, 1);
      expect(transport.pushManyCalls, 0);
      expect(fake.rowsFor('tasks').single['title'], 'v1');
      expect((await rig.sync.diagnostics()).pending, 0);
    });
  });
}
