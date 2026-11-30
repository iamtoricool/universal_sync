/// Executable conformance suite for [SyncTransport] adapters.
///
/// Adapter authors add this package as a dev dependency and point the suite at
/// their transport factory:
///
/// ```dart
/// // test/conformance_test.dart
/// import 'package:universal_sync_conformance/universal_sync_conformance.dart';
///
/// void main() {
///   runTransportContractSuite(
///     createTransport: MyBackendTransport.new,
///     entities: [
///       ConformanceEntity(
///         ref: SyncEntityRef(
///           table: 'tasks',
///           primaryKey: const ['id'],
///           updatedAtColumn: 'updated_at',
///           serverManagedColumns: const {'updated_at'},
///         ),
///         row: const {'id': 'placeholder', 'title': 'hello'},
///         delta: const {'title': 'updated'},
///       ),
///     ],
///   );
/// }
/// ```
library;

import 'dart:async';

import 'package:test/test.dart';
import 'package:universal_sync/universal_sync.dart';

/// One synced entity to exercise. Adapters supply a real entity ref and sample
/// data.
final class ConformanceEntity {
  const ConformanceEntity({
    required this.ref,
    required this.row,
    required this.delta,
    this.updatedRow,
  });

  final SyncEntityRef ref;

  /// Full after-image including every primary-key column, keyed by SQL column
  /// name. Omit [SyncEntityRef.serverManagedColumns]; the server owns them.
  final Map<String, Object?> row;

  /// Columns changed by an `update` (must be a strict subset of [row] keys).
  final Map<String, Object?> delta;

  /// Expected row after [delta] is merged; defaults to `{...row, ...delta}`.
  final Map<String, Object?>? updatedRow;
}

/// A single conformance expectation, usable without `package:test`.
///
/// When driving [transportContractCases] directly (a custom runner), apply
/// [skipReason] yourself: a case that cannot be exercised for the given
/// capabilities, or for the given entity shape, returns without asserting and
/// would otherwise count as a silent pass. [runTransportContractSuite] does
/// this for you and reports such cases as skipped.
final class ConformanceCase {
  const ConformanceCase({
    required this.name,
    required this.run,
    this.skipReason,
  }) : _entitySkipReason = null;

  const ConformanceCase._({
    required this.name,
    required this.run,
    this._entitySkipReason,
  }) : skipReason = null;

  final String name;

  /// Throws on failure (use `package:test`'s `expect` inside; it throws
  /// [TestFailure]).
  final Future<void> Function(ConformanceCaseContext context) run;

  /// Non-null ⇒ skip with this reason for the given capabilities.
  final String? Function(SyncTransportCapabilities capabilities)? skipReason;

  /// Entity-specific reason, used by [runTransportContractSuite] so a case
  /// that needs a particular entity shape is skipped only for the entities it
  /// cannot exercise.
  final String? Function(ConformanceEntity entity)? _entitySkipReason;
}

/// Everything a case needs: a fresh transport, the entity, and helpers.
final class ConformanceCaseContext {
  ConformanceCaseContext({
    required this.transport,
    required this.entity,
    required this.entityIndex,
  });

  final SyncTransport transport;
  final ConformanceEntity entity;
  final int entityIndex;

  /// Deterministic per-entity key value, e.g. `'conf-3-t1'`.
  ///
  /// Cases run on a fresh transport, so reusing a key across cases is safe;
  /// each case uses a distinct [suffix] for multi-row scenarios.
  String keyString([String suffix = '']) => suffix.isEmpty ? 'conf-$entityIndex' : 'conf-$entityIndex-$suffix';
}

/// Registers one `test()` per case. Call from your adapter's `test/` file.
///
/// [skip] holds case names (see [transportContractCases]) or full test names
/// (`'<table>: <case>'`) to skip regardless of capabilities.
void runTransportContractSuite({
  required SyncTransport Function() createTransport,
  required List<ConformanceEntity> entities,
  Set<String> skip = const {},
}) {
  final cases = transportContractCases(
    createTransport: createTransport,
    entities: entities,
  );

  // A throwaway transport exposes the adapter's advertised capabilities so
  // skip decisions can be made at registration time. Each test still receives
  // its own fresh transport.
  final probe = createTransport();
  final capabilities = probe.capabilities;
  unawaited(
    Future<void>.sync(probe.close).catchError((Object _) {
      // Capability inspection does not depend on close succeeding.
    }),
  );

  for (var index = 0; index < entities.length; index++) {
    final entity = entities[index];
    for (final contractCase in cases) {
      final testName = '${entity.ref.table}: ${contractCase.name}';
      final skipReason = skip.contains(contractCase.name) || skip.contains(testName)
          ? 'skipped by the caller'
          : contractCase.skipReason?.call(capabilities) ?? contractCase._entitySkipReason?.call(entity);

      test(
        testName,
        () async {
          final transport = createTransport();
          final context = ConformanceCaseContext(
            transport: transport,
            entity: entity,
            entityIndex: index,
          );
          try {
            await contractCase.run(context);
          } finally {
            // Case 12 exercises double-close; the contract makes this safe.
            await transport.close();
          }
        },
        skip: skipReason,
      );
    }
  }
}

/// Same expectations without registering tests, for custom runners.
///
/// [createTransport] is accepted for symmetry with
/// [runTransportContractSuite]; the returned cases operate on the transport
/// supplied through [ConformanceCaseContext.transport].
List<ConformanceCase> transportContractCases({
  required SyncTransport Function() createTransport,
  required List<ConformanceEntity> entities,
}) {
  return [
    ConformanceCase(
      name: 'push returns exactly one ack per change',
      run: (context) async {
        final ref = context.entity.ref;
        final outcome = await context.transport.push(
          PushBatch(
            entity: ref,
            changes: [
              _upsert(1, ref, _rowFor(context, 'a')),
              _upsert(2, ref, _rowFor(context, 'b')),
            ],
          ),
        );

        expect(outcome.acks, hasLength(2), reason: 'one ack per change');
        expect(
          outcome.acks.map((ack) => ack.sequence).toSet(),
          {1, 2},
          reason:
              'acks must correlate exactly with the pushed sequences; '
              'got ${outcome.acks.map((ack) => ack.sequence).toList()}',
        );
        for (final ack in outcome.acks) {
          expect(ack.status, ChangeStatus.applied, reason: 'sequence ${ack.sequence}');
        }
      },
    ),
    ConformanceCase(
      name: 'upsert is idempotent and last write wins',
      run: (context) async {
        final ref = context.entity.ref;
        final row = _rowFor(context);

        await context.transport.push(PushBatch(entity: ref, changes: [_upsert(1, ref, row)]));
        await context.transport.push(PushBatch(entity: ref, changes: [_upsert(2, ref, row)]));

        final rows = _allRows(await _pullAll(context.transport, ref));
        expect(rows, hasLength(1), reason: 're-upserting the same key must not duplicate the row');
        for (final entry in row.entries) {
          expect(rows.single[entry.key], entry.value, reason: 'column ${entry.key}');
        }
      },
    ),
    ConformanceCase(
      name: 'update merges the delta',
      run: (context) async {
        final ref = context.entity.ref;
        final row = _rowFor(context);
        final key = _keyOf(context);
        final delta = Map<String, Object?>.of(context.entity.delta);

        await context.transport.push(PushBatch(entity: ref, changes: [_upsert(1, ref, row)]));
        final outcome = await context.transport.push(
          PushBatch(entity: ref, changes: [_update(2, ref, _keyMap(context), delta)]),
        );
        expect(_singleAck(outcome, 2).status, ChangeStatus.applied);

        final pulled = _findRow(_allRows(await _pullAll(context.transport, ref)), ref, key);
        expect(pulled, isNotNull, reason: 'updated row $key missing from pull');

        final expected = Map<String, Object?>.of(context.entity.updatedRow ?? {...row, ...delta});
        for (final column in ref.primaryKey) {
          expected[column] = _keyMap(context)[column];
        }
        for (final entry in expected.entries) {
          expect(pulled![entry.key], entry.value, reason: 'expected merged column ${entry.key}');
        }
        for (final column in row.keys) {
          if (!delta.containsKey(column)) {
            expect(pulled![column], row[column], reason: 'untouched column $column must be preserved');
          }
        }
      },
    ),
    ConformanceCase(
      name: 'update of a missing row is acknowledged, never thrown',
      run: (context) async {
        final ref = context.entity.ref;
        final PushOutcome outcome;
        try {
          outcome = await context.transport.push(
            PushBatch(
              entity: ref,
              changes: [_update(1, ref, _keyMap(context, 'missing'), Map.of(context.entity.delta))],
            ),
          );
        } on SyncFailure {
          // A typed transport failure is a legitimate response; the rule under
          // test is that the adapter never leaks a raw backend exception.
          return;
        } on Object catch (error) {
          fail('push must not throw non-SyncFailure exceptions; threw ${error.runtimeType}: $error');
        }

        expect(outcome.acks, hasLength(1), reason: 'one ack per change');
        final ack = outcome.acks.single;
        expect(ack.sequence, 1);
        switch (ack.status) {
          case ChangeStatus.applied:
            break;
          case ChangeStatus.rejected:
            expect(ack.failure, isA<SyncFailure>(), reason: 'rejected changes must carry a SyncFailure');
          case ChangeStatus.superseded:
            fail('an update for a missing row must be applied or rejected, not superseded');
        }
      },
    ),
    ConformanceCase(
      name: 'delete of a missing row is applied',
      run: (context) async {
        final ref = context.entity.ref;
        final outcome = await context.transport.push(
          PushBatch(entity: ref, changes: [_delete(1, ref, _keyMap(context, 'missing'))]),
        );
        expect(outcome.acks, hasLength(1), reason: 'one ack per change');
        expect(outcome.acks.single.status, ChangeStatus.applied);
      },
    ),
    ConformanceCase(
      name: 'delete removes the row and reports it in pull',
      run: (context) async {
        final ref = context.entity.ref;
        final key = _keyOf(context);

        await context.transport.push(PushBatch(entity: ref, changes: [_upsert(1, ref, _rowFor(context))]));
        final outcome = await context.transport.push(
          PushBatch(entity: ref, changes: [_delete(2, ref, _keyMap(context))]),
        );
        expect(_singleAck(outcome, 2).status, ChangeStatus.applied);

        final pages = await _pullAll(context.transport, ref);
        expect(_findRow(_allRows(pages), ref, key), isNull, reason: 'deleted row must not be pulled again');
        final tombstones = _allDeletedKeys(pages);
        expect(
          tombstones.any((deleted) => _sameValues(deleted, key)),
          isTrue,
          reason: 'deleted key $key must appear in deletedKeys; got $tombstones',
        );
      },
    ),
    ConformanceCase(
      name: 'pull returns full rows',
      run: (context) async {
        final ref = context.entity.ref;
        final row = _rowFor(context);
        await context.transport.push(PushBatch(entity: ref, changes: [_upsert(1, ref, row)]));

        final pulled = _findRow(_allRows(await _pullAll(context.transport, ref)), ref, _keyOf(context));
        expect(pulled, isNotNull, reason: 'upserted row missing from pull');
        for (final column in row.keys) {
          expect(pulled!.containsKey(column), isTrue, reason: 'pulled rows must include column $column');
        }
      },
    ),
    ConformanceCase(
      name: 'pull paginates without skipping or duplicating',
      run: (context) async {
        final ref = context.entity.ref;
        const suffixes = ['a', 'b', 'c'];
        const pageLimit = 2;

        final seeded = <String>{
          for (final suffix in suffixes) _keyToken(_keyOf(context, suffix)),
        };
        final rows = [for (final suffix in suffixes) _rowFor(context, suffix)];
        final outcome = await context.transport.push(
          PushBatch(
            entity: ref,
            changes: [
              for (var index = 0; index < rows.length; index++) _upsert(index + 1, ref, rows[index]),
            ],
          ),
        );
        expect(outcome.acks, hasLength(seeded.length), reason: 'one ack per change');

        final seen = <String, int>{};
        SyncCursor? cursor;
        var pages = 0;
        while (true) {
          final page = await context.transport.pull(
            PullPageRequest(entity: ref, cursor: cursor, limit: pageLimit),
          );
          pages++;
          expect(
            pages,
            lessThanOrEqualTo(_maxPages),
            reason: 'pull did not terminate within $_maxPages pages',
          );
          if (page.hasMore) {
            expect(page.nextCursor, isNotNull, reason: 'page $pages set hasMore without a nextCursor');
          }
          for (final row in page.rows) {
            final token = _keyToken([for (final column in ref.primaryKey) row[column]]);
            expect(seeded, contains(token), reason: 'pull returned unknown key $token');
            seen[token] = (seen[token] ?? 0) + 1;
          }
          if (!page.hasMore) break;
          cursor = page.nextCursor;
        }

        expect(seen.keys.toSet(), seeded, reason: 'every seeded key must be pulled');
        for (final token in seeded) {
          expect(seen[token], 1, reason: 'key $token was pulled ${seen[token]} time(s)');
        }
      },
    ),
    ConformanceCase._(
      name: 'applied ack echoes serverRow for server-managed columns',
      run: (context) async {
        final ref = context.entity.ref;
        final managed = ref.serverManagedColumns;
        if (managed.isEmpty) return; // Custom runners have no skip hook.

        final outcome = await context.transport.push(
          PushBatch(entity: ref, changes: [_upsert(1, ref, _rowFor(context))]),
        );
        final ack = _singleAck(outcome, 1);
        expect(ack.status, ChangeStatus.applied);
        expect(ack.serverRow, isNotNull, reason: 'applied acks must echo serverRow for server-managed columns');
        for (final column in managed) {
          expect(
            ack.serverRow!.containsKey(column),
            isTrue,
            reason: 'serverRow is missing server-managed column $column',
          );
        }
      },
      entitySkipReason: (entity) => entity.ref.serverManagedColumns.isEmpty
          ? 'entity ${entity.ref.table} declares no server-managed columns'
          : null,
    ),
    ConformanceCase(
      name: 'idempotency replay does not duplicate',
      run: (context) async {
        final ref = context.entity.ref;
        final batch = PushBatch(entity: ref, changes: [_upsert(1, ref, _rowFor(context))]);

        final first = await context.transport.push(batch);
        final replay = await context.transport.push(batch);
        for (final ack in [...first.acks, ...replay.acks]) {
          expect(
            ack.status,
            isNot(ChangeStatus.rejected),
            reason: 'replaying an idempotency key must not reject sequence ${ack.sequence}',
          );
        }

        final rows = _allRows(await _pullAll(context.transport, ref));
        expect(rows, hasLength(1), reason: 'replaying an idempotency key must not duplicate the row');
      },
      skipReason: (capabilities) => capabilities.idempotency ? null : 'transport does not advertise idempotency',
    ),
    ConformanceCase(
      name: 'pushMany matches push',
      run: (context) async {
        final batches = <PushBatch>[];
        for (var index = 0; index < entities.length; index++) {
          final entity = entities[index];
          final entityContext = index == context.entityIndex
              ? context
              : ConformanceCaseContext(
                  transport: context.transport,
                  entity: entity,
                  entityIndex: index,
                );
          batches.add(
            PushBatch(entity: entity.ref, changes: [_upsert(1, entity.ref, _rowFor(entityContext))]),
          );
        }

        final results = await context.transport.pushMany(batches);
        expect(results, hasLength(batches.length), reason: 'one PushOutcome per entity');
        for (final batch in batches) {
          final outcome = results[batch.entity];
          expect(outcome, isNotNull, reason: 'pushMany returned no outcome for ${batch.entity.table}');
          expect(outcome!.acks, hasLength(batch.changes.length), reason: 'one ack per change');
          for (final ack in outcome.acks) {
            expect(ack.status, ChangeStatus.applied, reason: 'sequence ${ack.sequence}');
          }
        }
      },
      skipReason: (capabilities) {
        if (!capabilities.atomicMultiEntity) return 'transport does not advertise atomicMultiEntity';
        if (entities.length < 2) return 'pushMany needs at least two entities';
        return null;
      },
    ),
    ConformanceCase(
      name: 'close is idempotent',
      run: (context) async {
        await context.transport.close();
        await context.transport.close();
      },
    ),
  ];
}

const _maxPages = 20;

String _idempotencyKey(SyncEntityRef ref, int sequence) => 'conf:${ref.table}:$sequence';

SyncChange _upsert(int sequence, SyncEntityRef ref, Map<String, Object?> row) => SyncChange(
  sequence: sequence,
  kind: SyncChangeKind.upsert,
  idempotencyKey: _idempotencyKey(ref, sequence),
  key: {for (final column in ref.primaryKey) column: row[column]},
  row: row,
);

SyncChange _update(
  int sequence,
  SyncEntityRef ref,
  Map<String, Object?> key,
  Map<String, Object?> delta,
) => SyncChange(
  sequence: sequence,
  kind: SyncChangeKind.update,
  idempotencyKey: _idempotencyKey(ref, sequence),
  key: key,
  delta: delta,
);

SyncChange _delete(int sequence, SyncEntityRef ref, Map<String, Object?> key) => SyncChange(
  sequence: sequence,
  kind: SyncChangeKind.delete,
  idempotencyKey: _idempotencyKey(ref, sequence),
  key: key,
);

List<Object?> _keyOf(ConformanceCaseContext context, [String suffix = '']) => [
  for (final column in context.entity.ref.primaryKey) _keyValue(context, column, suffix),
];

Map<String, Object?> _keyMap(ConformanceCaseContext context, [String suffix = '']) => {
  for (final column in context.entity.ref.primaryKey) column: _keyValue(context, column, suffix),
};

Object? _keyValue(ConformanceCaseContext context, String column, String suffix) {
  final template = context.entity.row[column];
  final composite = context.entity.ref.primaryKey.length > 1;
  final token = context.keyString(composite ? (suffix.isEmpty ? column : '$column-$suffix') : suffix);
  if (template is int) {
    // Int primary keys stay ints on the wire; fold the deterministic token so
    // keys remain stable without depending on String.hashCode.
    return token.codeUnits.fold<int>(7, (hash, unit) => (hash * 31 + unit) & 0x3fffffff);
  }
  return token;
}

Map<String, Object?> _rowFor(ConformanceCaseContext context, [String suffix = '']) {
  final row = Map<String, Object?>.of(context.entity.row);
  final key = _keyOf(context, suffix);
  final columns = context.entity.ref.primaryKey;
  for (var index = 0; index < columns.length; index++) {
    row[columns[index]] = key[index];
  }
  return row;
}

Future<List<PullPage>> _pullAll(SyncTransport transport, SyncEntityRef ref) async {
  final pages = <PullPage>[];
  SyncCursor? cursor;
  for (var pageIndex = 0; pageIndex < _maxPages; pageIndex++) {
    final page = await transport.pull(PullPageRequest(entity: ref, cursor: cursor, limit: 100));
    pages.add(page);
    if (!page.hasMore) return pages;
    expect(page.nextCursor, isNotNull, reason: 'page $pageIndex set hasMore without a nextCursor');
    cursor = page.nextCursor;
  }
  fail('pull did not terminate within $_maxPages pages');
}

List<Map<String, Object?>> _allRows(List<PullPage> pages) => [
  for (final page in pages) ...page.rows,
];

List<List<Object?>> _allDeletedKeys(List<PullPage> pages) => [
  for (final page in pages) ...page.deletedKeys,
];

ChangeAck _singleAck(PushOutcome outcome, int sequence) {
  final matches = [
    for (final ack in outcome.acks)
      if (ack.sequence == sequence) ack,
  ];
  expect(
    matches,
    hasLength(1),
    reason:
        'expected exactly one ack for sequence $sequence; '
        'got ${outcome.acks.map((ack) => ack.sequence).toList()}',
  );
  return matches.single;
}

Map<String, Object?>? _findRow(List<Map<String, Object?>> rows, SyncEntityRef ref, List<Object?> key) {
  for (final row in rows) {
    if (_rowMatchesKey(row, ref, key)) return row;
  }
  return null;
}

bool _rowMatchesKey(Map<String, Object?> row, SyncEntityRef ref, List<Object?> key) {
  for (var index = 0; index < ref.primaryKey.length; index++) {
    if (row[ref.primaryKey[index]] != key[index]) return false;
  }
  return true;
}

bool _sameValues(List<Object?> left, List<Object?> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}

String _keyToken(List<Object?> key) => key.map((value) => '$value').join('|');
