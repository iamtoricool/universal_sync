import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';

import '../conflict.dart';
import '../context.dart';
import '../contract/cancel.dart';
import '../contract/change.dart';
import '../contract/delivery.dart';
import '../contract/failures.dart';
import '../contract/pull.dart';
import '../contract/session.dart';
import '../contract/transport.dart';
import '../entity/sync_entity.dart';
import '../events.dart';
import '../journal/sync_journal.dart';
import '../options.dart';
import '../report.dart';
import '../schema/schema.dart';
import '../sync_table.dart';

/// The offline-first sync engine.
///
/// Construction is asynchronous because the package-owned schema is installed
/// and validated against the caller's database.
final class UniversalSync<DB extends GeneratedDatabase> {
  UniversalSync._({
    required this.db,
    required this.entities,
    required this.transport,
    required this.session,
    required this.options,
    required this.schema,
    required this.journal,
    required this.bootstrapPolicy,
    required this.instanceId,
    required this.installId,
  }) : _byName = {for (final entity in entities) entity.ref.table: entity},
       _lastUser = session.userId {
    _context = SyncContext(
      db: db,
      schema: schema,
      journal: journal,
      options: options,
      session: session,
      emit: _emit,
      onWrite: _scheduleAutoDrain,
    );
    _events = StreamController<SyncEvent>.broadcast(onListen: _flushOpenEvents);
    // The session listener is attached by [_attachSession] only after a
    // successful validation: a listener attached here would outlive a failed
    // open() (the caller never receives the instance) and a later user switch
    // would purge durable sync state through an unreachable object.
  }

  /// Installs the sync schema, validates entities and capabilities, and
  /// recovers leases left behind by a previous process.
  ///
  /// Validation that can run once the engine exists — package-table shape,
  /// declared entity columns, and transport capabilities — is performed on the
  /// constructed instance. On failure the instance records
  /// [SyncStatus.schemaError], emits [SyncSchemaMismatchEvent] on its streams,
  /// mirrors it to [openEvents], and then `open()` rethrows the typed error so
  /// the public contract is unchanged.
  ///
  /// [SyncSchemaTooNew] and other failures raised by the schema install itself
  /// still propagate from within the install transaction: at that point the
  /// sync tables the status/event streams depend on do not exist yet, so there
  /// is no instance to report from.
  static Future<UniversalSync<DB>> open<DB extends GeneratedDatabase>({
    required DB database,
    required List<SyncEntityBase> entities,
    required SyncTransport transport,
    SyncSession session = const AnonymousSession(),
    SyncOptions options = const SyncOptions(),
    SyncBootstrap bootstrap = const SkipBootstrap(),
  }) async {
    final byName = <String, SyncEntityBase>{};
    for (final entity in entities) {
      if (byName.containsKey(entity.ref.table)) {
        throw ArgumentError(
          'Entity "${entity.ref.table}" is registered twice. Each table may '
          'only be synced once.',
        );
      }
      byName[entity.ref.table] = entity;
    }

    // Install without inline validation so the column/capability checks below
    // run against a live instance and can be observed before open() rethrows.
    final schema = await SyncSchema.install(
      database,
      validate: false,
    );

    final journal = SyncJournal(
      db: database,
      schema: schema,
      options: options,
      clock: options.clock,
    );

    final sync = UniversalSync._(
      db: database,
      entities: List.unmodifiable(entities),
      transport: transport,
      session: session,
      options: options,
      schema: schema,
      journal: journal,
      bootstrapPolicy: bootstrap,
      installId: await schema.metaValue('install_id') ?? 'install',
      instanceId:
          options.instanceId ??
          'inst-${DateTime.now().toUtc().microsecondsSinceEpoch.toRadixString(36)}'
              '-${Random().nextInt(1 << 32).toRadixString(36)}',
    );

    // Validate before recovering leases: the lease recovery runs generated
    // queries over every column, so it must not run against a mismatched table.
    // Any failure after construction must not leak a live, unreachable
    // instance, so tear it down before rethrowing. This includes subscribing to
    // the session: a failed startup purge or a session getter that throws would
    // otherwise leave the subscription attached and the controllers open.
    try {
      await sync._validateOpen();
      await journal.recoverLeases();
      await sync._detectCascadeWarnings();
      // Only a fully validated instance subscribes to the session; a listener
      // attached earlier would survive a failed open() and could purge durable
      // sync state when the user switches later. A user change during the
      // awaits above has no subscriber yet (a broadcast stream drops it), so
      // _attachSession reconciles the current user once listening.
      await sync._attachSession();
    } catch (_) {
      await sync._abortOpen();
      rethrow;
    }
    // Signal recovery to a startup subscriber: openStatus emits schemaError on
    // failure, so a successful open emits idle for symmetry.
    _openStatusController.add(SyncStatus.idle);
    return sync;
  }

  final DB db;
  final List<SyncEntityBase> entities;
  final SyncTransport transport;
  final SyncSession session;
  final SyncOptions options;
  final SyncSchema schema;
  final SyncJournal journal;
  final SyncBootstrap bootstrapPolicy;
  final String instanceId;
  final String installId;

  final Map<String, SyncEntityBase> _byName;
  late final SyncContext _context;
  StreamSubscription<String?>? _sessionSub;
  String? _lastUser;

  /// Set once [dispose] (or [open]'s abort path) has torn the instance down.
  bool _disposed = false;

  DateTime get _now => options.clock.now().toUtc();

  /// Whether a `notSent` failure may be trusted as "provably never delivered".
  ///
  /// Only a transport that advertises
  /// [SyncTransportCapabilities.deliveryCertainty] can make that promise. For
  /// every other adapter the engine takes the conservative `maybeApplied`
  /// path, because a misreported `notSent` can drop an update.
  bool get _honorsDeliveryCertainty => transport.capabilities.deliveryCertainty;

  // ── Public surface ────────────────────────────────────────────────────────

  late final StreamController<SyncEvent> _events;

  /// Open-time events (schema warnings) recorded before any listener attached.
  ///
  /// `open()` runs its warnings before a caller can subscribe, so a plain
  /// broadcast controller would drop them. They are buffered here and replayed
  /// to the first listener on [events].
  final List<SyncEvent> _openEventBuffer = [];
  bool _openEventsFlushed = false;

  /// Events raised by [open] even when it fails and returns no instance.
  ///
  /// Attach a listener before calling [open] to observe open-time validation
  /// failures ([SyncSchemaMismatchEvent], [TransportContractViolation]) that
  /// would otherwise be lost when [open] throws.
  static final StreamController<SyncEvent> _openEventsController = StreamController<SyncEvent>.broadcast();

  /// Broadcast stream of events that occur while [open] runs.
  ///
  /// Survives an unsuccessful [open]: subscribe first, then call [open]. This
  /// includes [SyncSchemaWarning]s for `ON DELETE CASCADE` foreign keys and, on
  /// failure, the [SyncSchemaMismatchEvent] that precedes the thrown error.
  ///
  /// A successful [open] also replays those warnings on the returned instance's
  /// [events] stream. A caller that subscribes to **both** this stream and the
  /// instance's [events] will therefore see each open-time warning twice; pick
  /// one, or de-duplicate by [SyncEvent.at] and [SyncSchemaWarning.table].
  ///
  /// Process-wide: this is a single static stream shared by every [open] call
  /// in the isolate. It is never closed by [dispose] (there is no instance to
  /// own it), so subscribers should cancel their own subscriptions when done.
  ///
  /// These events carry no `installId`/`instanceId`: they are raised before
  /// the instance exists (and, on failure, before any is returned), so there is
  /// nothing to attribute them to. Correlate them with the surrounding startup
  /// log instead, or use the instance's own `events`/`diagnostics()` once
  /// [open] succeeds.
  static Stream<SyncEvent> get openEvents => _openEventsController.stream;

  static final StreamController<SyncStatus> _openStatusController = StreamController<SyncStatus>.broadcast();

  /// Broadcast stream of [SyncStatus] transitions observed by [open].
  ///
  /// Emits [SyncStatus.schemaError] when schema validation fails, before
  /// [open] throws, so a startup indicator can reflect the failure even though
  /// no instance is returned. A successful [open] emits [SyncStatus.idle], so a
  /// subscriber can observe recovery.
  ///
  /// Process-wide and never disposed, like [openEvents]; cancel per-call
  /// subscriptions when finished.
  static Stream<SyncStatus> get openStatus => _openStatusController.stream;

  /// Warnings raised while validating the local schema at `open()`.
  ///
  /// Currently this reports synced tables that participate in an `ON DELETE
  /// CASCADE`. The same warnings are delivered on [events] to the first
  /// listener.
  List<SyncSchemaWarning> get schemaWarnings => _schemaWarnings;
  List<SyncSchemaWarning> _schemaWarnings = const [];

  Stream<SyncEvent> get events => _events.stream;

  final StreamController<SyncStatus> _statusController = StreamController<SyncStatus>.broadcast();

  SyncStatus _status = SyncStatus.idle;

  SyncStatus get status => _status;

  Stream<SyncStatus> get statusStream => _statusController.stream;

  String? _lastError;

  /// Typed write facade for [entity].
  SyncTable<Tbl, Row, Key> table<Tbl extends Table, Row extends DataClass, Key extends Object>(
    SyncEntity<Tbl, Row, Key> entity,
  ) => SyncTable<Tbl, Row, Key>(_context, entity);

  Future<SyncReport>? _drainInFlight;
  Timer? _debounce;

  /// Pushes pending changes. Concurrent calls share one drain.
  Future<SyncReport> drain({SyncCancelToken? cancel}) {
    final inFlight = _drainInFlight;
    if (inFlight != null) return inFlight;
    final future = _drain(cancel).whenComplete(() => _drainInFlight = null);
    _drainInFlight = future;
    return future;
  }

  /// Pulls remote changes for every registered entity.
  Future<SyncReport> pull({SyncCancelToken? cancel}) async {
    final watch = Stopwatch()..start();
    _setStatus(SyncStatus.pulling);
    var pulled = 0;
    var conflicts = 0;
    try {
      for (final adapter in entities) {
        if (cancel?.isCancelled ?? false) break;
        var cursor = await journal.cursorFor(adapter.ref.table);
        var hasMore = true;
        while (hasMore) {
          if (cancel?.isCancelled ?? false) break;

          // A cursor restored from the journal must be one the adapter can
          // serve. Sending it anyway would silently corrupt the pull position.
          if (cursor != null && !_supportsCursor(cursor)) {
            _emit(
              TransportContractViolation(
                at: _now,
                message: _unsupportedCursorMessage(
                  adapter.ref.table,
                  cursor,
                  stored: true,
                ),
              ),
            );
            break;
          }

          final PullPage page;
          try {
            page = await transport.pull(
              PullPageRequest(
                entity: adapter.ref,
                cursor: cursor,
                limit: options.pullPageSize,
              ),
            );
          } on AuthFailure catch (error) {
            _lastError = error.message;
            _emit(AuthRequired(at: _now, error: error));
            _setStatus(SyncStatus.authRequired);
            return SyncReport(pulled: pulled, conflicts: conflicts);
          } on SyncFailure catch (error) {
            _lastError = error.message;
            _emit(OfflineDetected(at: _now, error: error));
            _setStatus(SyncStatus.offline);
            return SyncReport(pulled: pulled, conflicts: conflicts);
          }

          if (page.hasMore && page.nextCursor == null) {
            _emit(
              TransportContractViolation(
                at: _now,
                message:
                    'hasMore is true but nextCursor is null for '
                    '${adapter.ref.table}',
              ),
            );
            break;
          }

          // A cursor the engine cannot hand back on the next request must not
          // be persisted, or the pull position would be silently corrupted.
          // Stop before applying this page: the previous cursor still points
          // at it, so a fixed adapter resumes exactly here.
          final next = page.nextCursor;
          if (next != null && !_supportsCursor(next)) {
            _emit(
              TransportContractViolation(
                at: _now,
                message: _unsupportedCursorMessage(
                  adapter.ref.table,
                  next,
                  stored: false,
                ),
              ),
            );
            break;
          }

          var pagePulled = 0;
          await db.transaction(() async {
            final rows = <Map<String, Object?>>[];
            final keys = <String>[];
            for (final row in page.rows) {
              try {
                final parts = adapter.keyPartsFromJsonRow(row);
                rows.add(row);
                keys.add(adapter.keyJsonOfParts(parts));
              } catch (error) {
                _emit(
                  SyncRowRejected(
                    at: _now,
                    entity: adapter.ref.table,
                    message: 'Could not derive a key: $error',
                  ),
                );
              }
            }

            final tombstones = await journal.tombstoneKeys(
              adapter.ref.table,
              keys,
            );
            final pending = await journal.pendingKeys(adapter.ref.table, keys);

            for (final row in rows) {
              try {
                final parts = adapter.keyPartsFromJsonRow(row);
                if (parts.isEmpty || parts.any((part) => part == null)) {
                  _emit(
                    SyncRowRejected(
                      at: _now,
                      entity: adapter.ref.table,
                      message: 'Remote row is missing its primary key.',
                    ),
                  );
                  continue;
                }
                final keyJson = adapter.keyJsonOfParts(parts);

                if (tombstones.contains(keyJson)) continue;

                final owner = adapter.ownerFromJson(row);
                final user = session.userId;
                if (owner != null && user != null && owner != user) {
                  _emit(
                    SyncRowRejected(
                      at: _now,
                      entity: adapter.ref.table,
                      message: 'Row owned by $owner was skipped for user $user',
                    ),
                  );
                  continue;
                }

                if (pending.contains(keyJson)) {
                  final outcome = await _resolveConflict(adapter, parts, row);
                  conflicts += outcome.conflicts;
                  if (outcome.applied) pagePulled++;
                  continue;
                }

                if (options.skipUnchangedPulls) {
                  final local = await adapter.readLocalByParts(db, parts);
                  if (local != null) {
                    final localTs = adapter.updatedAtFromJson(local);
                    final remoteTs = adapter.updatedAtFromJson(row);
                    if (localTs != null && remoteTs != null && !remoteTs.isAfter(localTs)) {
                      continue;
                    }
                  }
                }

                await adapter.applyRemoteRow(db, row);
                pagePulled++;
              } catch (error) {
                _emit(
                  SyncRowRejected(
                    at: _now,
                    entity: adapter.ref.table,
                    message: 'Could not apply remote row: $error',
                  ),
                );
              }
            }

            for (final parts in page.deletedKeys) {
              final pendingEntries = await journal.entriesForKey(
                adapter.ref.table,
                parts,
              );

              if (pendingEntries.isNotEmpty) {
                final policy = options.conflictPolicy;
                if (policy is ClientWins) {
                  conflicts++;
                  continue;
                }
                if (policy is ManualConflicts) {
                  await journal.openConflict(
                    entity: adapter.ref.table,
                    keyParts: parts,
                    local: pendingEntries.first.row,
                    remote: const {'__deleted__': true},
                    localStatus: pendingEntries.first.state,
                  );
                  conflicts++;
                  continue;
                }
                await journal.deleteOutboxForKey(adapter.ref.table, parts);
              }

              await journal.recordRemoteTombstone(adapter.ref.table, parts);
              await adapter.deleteByParts(db, parts);
            }

            await journal.setCursor(adapter.ref.table, next);
          });

          pulled += pagePulled;
          _emit(
            RowsPulled(
              at: _now,
              entity: adapter.ref.table,
              rowCount: pagePulled,
              hadMore: page.hasMore,
            ),
          );

          cursor = next;
          hasMore = page.hasMore;
        }
      }
    } finally {
      watch.stop();
      if (_status == SyncStatus.pulling) {
        _setStatus(SyncStatus.idle);
      }
    }
    return SyncReport(
      pulled: pulled,
      conflicts: conflicts,
      elapsed: watch.elapsed,
    );
  }

  /// Push, then pull. Bootstraps once if configured.
  ///
  /// Both phases run by default, matching `drain()` + `pull()`: PLAN.md §5.4
  /// defines `syncNow()` as "push then pull".
  Future<SyncReport> syncNow({
    bool push = true,
    bool pull = true,
    SyncCancelToken? cancel,
  }) async {
    final bootstrapReport = await bootstrap(cancel: cancel);
    final pushReport = push ? await drain(cancel: cancel) : const SyncReport();
    final pullReport = pull ? await this.pull(cancel: cancel) : const SyncReport();
    return SyncReport(
      pushed: pushReport.pushed + bootstrapReport.pushed,
      failed: pushReport.failed + pullReport.failed,
      parked: pushReport.parked,
      pulled: pullReport.pulled,
      conflicts: pullReport.conflicts,
      coalesced: bootstrapReport.coalesced,
      cancelled: pushReport.cancelled,
      elapsed: pushReport.elapsed + pullReport.elapsed,
    );
  }

  /// Runs the configured first-run policy exactly once.
  ///
  /// Uploads are **chunked and resumable** (PLAN.md §5.8): one entity is
  /// processed at a time and each chunk of [SyncOptions.bootstrapChunkSize]
  /// rows commits its outbox upserts together with a progress marker in
  /// `us_meta`. An interrupted call therefore resumes at the next un-enqueued
  /// row; re-enqueuing an already-processed row is harmless because the
  /// journal coalesces it. `bootstrap_done='1'` is written in the same
  /// transaction as the final chunk, so the policy is never recorded as
  /// finished while rows are still missing.
  ///
  /// The report's `coalesced` count covers the rows enqueued by this call.
  Future<SyncReport> bootstrap({SyncCancelToken? cancel}) async {
    if (await schema.metaValue('bootstrap_done') == '1') {
      return const SyncReport();
    }

    switch (bootstrapPolicy) {
      // Cancellation is honoured before the policy commits anything: a
      // cancelled first run must be replayable, not silently recorded.
      case SkipBootstrap():
        if (cancel?.isCancelled ?? false) return const SyncReport();
        await _markBootstrapDone();
        return const SyncReport();

      case ServerWinsBootstrap():
        if (cancel?.isCancelled ?? false) return const SyncReport();
        await db.transaction(() async {
          await journal.resetCursors();
          await schema.setMetaValue('bootstrap_done', '1');
          await schema.setMetaValue(_bootstrapProgressKey, '');
        });
        return const SyncReport();

      case UploadLocal():
      case MergeByUpdatedAt():
        return _uploadLocalChunked(cancel: cancel);
    }
  }

  /// `us_meta` key holding the resumable upload position.
  ///
  /// Stores `{"entity": <table>, "after": <sort key>}`: the first row of
  /// [entity] that still needs an upsert. Absent or empty means "start at the
  /// first registered entity". The position is part of the same transaction as
  /// the chunk it describes, so it can only ever trail committed work.
  static const String _bootstrapProgressKey = 'bootstrap_progress';

  Future<void> _markBootstrapDone() async {
    await db.transaction(() async {
      await schema.setMetaValue('bootstrap_done', '1');
      await schema.setMetaValue(_bootstrapProgressKey, '');
    });
  }

  /// Enqueues every local row as an upsert, one entity and one chunk per
  /// transaction, resuming from the position persisted by a previous call.
  Future<SyncReport> _uploadLocalChunked({SyncCancelToken? cancel}) async {
    final chunkSize = options.bootstrapChunkSize < 1 ? 1 : options.bootstrapChunkSize;
    final progress = await _readBootstrapProgress();

    // A marker for an entity that is no longer registered cannot be resumed:
    // start over. Re-enqueueing is idempotent, so this stays safe.
    final resumeEntity = progress == null
        ? null
        : entities.any((adapter) => adapter.ref.table == progress.entity)
        ? progress.entity
        : null;
    final startEntity = resumeEntity == null ? 0 : entities.indexWhere((adapter) => adapter.ref.table == resumeEntity);

    var enqueued = 0;
    for (var entityIndex = startEntity; entityIndex < entities.length; entityIndex++) {
      // Cancellation must stay cooperative even when the remaining entities are
      // empty: without this check the loop would fall through to
      // [_markBootstrapDone] and record a cancelled run as completed.
      if (cancel?.isCancelled ?? false) {
        return SyncReport(coalesced: enqueued);
      }
      final adapter = entities[entityIndex];
      final rows = (await adapter.readAllLocal(db)).toList();
      // `readAllLocal` does not promise an order, so sort by the declared
      // primary-key columns. The persisted position is one of those sort keys
      // and stays meaningful across runs even if rows were added or removed.
      final sortKeys = <String>[for (final row in rows) _bootstrapSortKey(adapter.ref.primaryKey, row)];
      final order = List<int>.generate(rows.length, (index) => index)
        ..sort((a, b) => sortKeys[a].compareTo(sortKeys[b]));

      var position = 0;
      if (progress != null && adapter.ref.table == resumeEntity) {
        position = _resumePosition(sortKeys, order, progress.after);
      }

      while (position < order.length) {
        if (cancel?.isCancelled ?? false) {
          return SyncReport(coalesced: enqueued);
        }

        final end = position + chunkSize > order.length ? order.length : position + chunkSize;
        final chunk = <int>[for (var i = position; i < end; i++) order[i]];
        final atEnd = end >= order.length;
        final lastEntity = entityIndex == entities.length - 1;

        await db.transaction(() async {
          for (final index in chunk) {
            final row = rows[index];
            await journal.enqueueUpsert(
              adapter.ref.table,
              adapter.keyPartsFromJsonRow(row),
              row,
            );
          }

          if (atEnd && lastEntity) {
            await schema.setMetaValue('bootstrap_done', '1');
            await schema.setMetaValue(_bootstrapProgressKey, '');
          } else {
            // Point at the next row, or at the first row of the next entity.
            final nextEntity = atEnd ? entities[entityIndex + 1] : adapter;
            await schema.setMetaValue(
              _bootstrapProgressKey,
              jsonEncode({
                'entity': nextEntity.ref.table,
                'after': atEnd ? null : sortKeys[chunk.last],
              }),
            );
          }
        });

        // Count only committed chunks so a rolled-back transaction cannot
        // inflate the report.
        enqueued += chunk.length;
        position = end;
      }
    }

    // Every remaining entity was empty, so nothing above could observe the
    // cancellation. A cancelled run must not be recorded as finished, or it
    // would be indistinguishable from a completed one and unrecoverable.
    if (cancel?.isCancelled ?? false) {
      return SyncReport(coalesced: enqueued);
    }

    // Every entity was empty, or the position already pointed past the last
    // one: record the finished policy without touching the outbox.
    await _markBootstrapDone();
    return SyncReport(coalesced: enqueued);
  }

  /// Deterministic ordering key for [row] built from the entity's primary key.
  static String _bootstrapSortKey(List<String> primaryKey, Map<String, Object?> row) {
    if (primaryKey.isEmpty) return jsonEncode(row);
    return primaryKey.map((column) => '${row[column]}').join('\u0000');
  }

  /// Index of the first row whose sort key sorts after [after].
  static int _resumePosition(List<String> sortKeys, List<int> order, String? after) {
    if (after == null) return 0;
    var position = 0;
    while (position < order.length && sortKeys[order[position]].compareTo(after) <= 0) {
      position++;
    }
    return position;
  }

  Future<_BootstrapProgress?> _readBootstrapProgress() async {
    final raw = await schema.metaValue(_bootstrapProgressKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final entity = decoded['entity'];
      if (entity is! String || entity.isEmpty) return null;
      final after = decoded['after'];
      return _BootstrapProgress(entity, after is String ? after : null);
    } on FormatException {
      // A hand-edited or truncated marker is not recoverable: restart.
      return null;
    }
  }

  Future<SyncDiagnostics> diagnostics() async {
    final installId = await schema.metaValue('install_id') ?? 'unknown';
    final schemaVersion = int.tryParse(await schema.metaValue('schema_version') ?? '') ?? 0;
    final pragmas = await schema.pragmaValues();
    return SyncDiagnostics(
      pending: await journal.countOutbox('pending'),
      inflight: await journal.countOutbox('inflight'),
      tombstones: await journal.countTombstones(),
      conflicts: await journal.countConflicts(),
      parked: await journal.countDeadLetters(),
      outboxBytes: await journal.outboxBytes(),
      installId: installId,
      schemaVersion: schemaVersion,
      lastError: _lastError,
      pragmas: pragmas,
      warnings: SyncDiagnostics.warningsFor(pragmas),
    );
  }

  Future<List<ConflictRecord>> conflicts() => journal.listConflicts();

  Stream<List<ConflictRecord>> watchConflicts() async* {
    yield await conflicts();
    yield* Stream<void>.periodic(const Duration(seconds: 2)).asyncMap((_) => conflicts());
  }

  Future<void> resolveConflict(int id, ConflictResolution resolution) async {
    final record = await journal.conflictById(id);
    if (record == null) return;
    final adapter = _byName[record.entity];
    if (adapter == null) return;

    if (resolution is AcceptServer) {
      final parts = (jsonDecode(record.keyJson) as List).cast<Object?>();
      await db.transaction(() async {
        await adapter.applyRemoteRow(db, record.remote);
        await journal.deleteOutboxForKey(record.entity, parts);
        await journal.resolveConflictRow(id);
      });
    } else {
      await journal.resolveConflictRow(id);
    }
  }

  Future<int> retryParked() => journal.retryParked();

  Future<int> discardParked() => journal.discardParked();

  Future<void> purge({bool localData = false}) async {
    // One transaction covers the journal wipe, the optional local deletes and
    // the bootstrap bookkeeping: a crash midway must not leave the outbox
    // empty while `bootstrap_progress` still claims rows were uploaded.
    await db.transaction(() async {
      await journal.purgeAll();
      if (localData) {
        for (final adapter in entities) {
          await adapter.deleteAllLocal(db);
        }
      }
      await schema.setMetaValue('bootstrap_done', '0');
      await schema.setMetaValue(_bootstrapProgressKey, '');
    });
  }

  /// Explicit logout: [`purge(localData: true)`] (PLAN §5.7).
  ///
  /// Clears sync state (outbox, cursors, tombstones, conflicts, dead letters,
  /// `bootstrap_done`) *and* every synced local row, so the next user starts
  /// from an empty install.
  Future<void> logout() => purge(localData: true);

  Future<void> dispose() async {
    // Idempotent: a second call — or a call after a failed open already ran
    // _abortOpen — must not release leases or close the transport again.
    if (_disposed) return;
    _disposed = true;
    _debounce?.cancel();
    await _sessionSub?.cancel();
    await journal.releaseAllLeases();
    await transport.close();
    if (!_events.isClosed) await _events.close();
    if (!_statusController.isClosed) await _statusController.close();
  }

  // ── Drain internals ───────────────────────────────────────────────────────

  Future<SyncReport> _drain(SyncCancelToken? cancel) async {
    final watch = Stopwatch()..start();
    _setStatus(SyncStatus.draining);
    _emit(DrainStarted(at: _now));
    var pushed = 0;
    var failed = 0;
    var parked = 0;

    try {
      var iterations = 0;
      var stop = false;

      while (!stop && iterations < options.maxDrainIterations && watch.elapsed < options.drainTimeBudget) {
        if (cancel?.isCancelled ?? false) break;

        final claimed = await journal.claim(
          limit: options.pushBatchSize,
          instanceId: instanceId,
          lease: options.lease,
        );
        if (claimed.isEmpty) break;

        final groups = <String, List<OutboxEntry>>{};
        for (final entry in claimed) {
          groups.putIfAbsent(entry.entity, () => []).add(entry);
        }

        for (final group in groups.entries) {
          if (cancel?.isCancelled ?? false) break;
          final adapter = _byName[group.key];
          if (adapter == null) {
            await db.transaction(() async {
              for (final entry in group.value) {
                await journal.releaseMaybeApplied(
                  entry,
                  const PermanentFailure('entity is no longer registered'),
                  _now,
                  countFailure: true,
                );
              }
            });
            failed += group.value.length;
            continue;
          }

          for (final chunk in _chunks(group.value)) {
            final batch = PushBatch(
              entity: adapter.ref,
              changes: [
                for (final entry in chunk) entry.toChange(installId, adapter.ref),
              ],
              attempt: chunk.first.attempts,
            );

            final PushOutcome outcome;
            try {
              outcome = await transport.push(batch);
            } catch (thrown) {
              final error = thrown is SyncFailure ? thrown : TransientFailure(thrown.toString());
              final next = _retryAt(chunk.first, error);
              final notSent =
                  _honorsDeliveryCertainty &&
                  error.certainty == DeliveryCertainty.notSent &&
                  (error is TransientFailure || error is RateLimited);
              await db.transaction(() async {
                for (final entry in chunk) {
                  if (notSent) {
                    final newer = await journal.releaseNotSent(
                      entry,
                      error,
                      next,
                    );
                    if (newer != null) {
                      await _promoteEntry(adapter, newer);
                    }
                  } else {
                    await journal.releaseMaybeApplied(
                      entry,
                      error,
                      next,
                      countFailure: false,
                    );
                  }
                }
              });
              failed += chunk.length;
              if (error is AuthFailure) {
                _lastError = error.message;
                _emit(AuthRequired(at: _now, error: error));
                _setStatus(SyncStatus.authRequired);
              } else {
                _lastError = error.message;
                _emit(
                  RetryScheduled(
                    at: _now,
                    entity: adapter.ref.table,
                    keyJson: chunk.first.keyJson,
                    nextAttemptAt: next,
                    failure: error,
                  ),
                );
                _emit(OfflineDetected(at: _now, error: error));
              }
              stop = true;
              break;
            }

            final stats = await _handleOutcome(batch, chunk, adapter, outcome);
            pushed += stats.pushed;
            failed += stats.failed;
            parked += stats.parked;
            if (stats.stop) {
              stop = true;
              break;
            }
          }
          if (stop) break;
        }

        iterations++;
      }

      await _maintenance();
    } finally {
      watch.stop();
      if (_status == SyncStatus.draining) {
        _setStatus(SyncStatus.idle);
      }
      _emit(DrainCompleted(at: _now, pushed: pushed, failed: failed));
    }

    return SyncReport(
      pushed: pushed,
      failed: failed,
      parked: parked,
      elapsed: watch.elapsed,
    );
  }

  /// Splits an entity batch so a push request respects [SyncOptions.maxBatchBytes].
  List<List<OutboxEntry>> _chunks(List<OutboxEntry> entries) {
    final chunks = <List<OutboxEntry>>[];
    var current = <OutboxEntry>[];
    var bytes = 0;
    for (final entry in entries) {
      final size = utf8.encode(entry.payloadJson).length + entry.keyJson.length;
      if (current.isNotEmpty && bytes + size > options.maxBatchBytes) {
        chunks.add(current);
        current = <OutboxEntry>[];
        bytes = 0;
      }
      current.add(entry);
      bytes += size;
    }
    if (current.isNotEmpty) chunks.add(current);
    return chunks;
  }

  Future<_DrainStats> _handleOutcome(
    PushBatch batch,
    List<OutboxEntry> entries,
    SyncEntityBase adapter,
    PushOutcome outcome,
  ) async {
    final acks = outcome.normalizedAcks;
    final bySequence = <int, ChangeAck>{};
    var invalid = false;
    for (final ack in acks) {
      if (bySequence.containsKey(ack.sequence)) invalid = true;
      bySequence[ack.sequence] = ack;
    }
    if (invalid ||
        bySequence.length != entries.length ||
        entries.any((entry) => !bySequence.containsKey(entry.sequence))) {
      await db.transaction(() async {
        for (final entry in entries) {
          await journal.releaseMaybeApplied(
            entry,
            const TransientFailure('transport returned incomplete acks'),
            _now,
            countFailure: false,
          );
        }
      });
      _emit(
        TransportContractViolation(
          at: _now,
          message:
              'Transport acks do not cover every sequence for '
              '${adapter.ref.table}',
        ),
      );
      return const _DrainStats(stop: true);
    }

    var pushed = 0;
    var failed = 0;
    var parked = 0;
    var stop = false;

    await db.transaction(() async {
      for (final entry in entries) {
        final ack = bySequence[entry.sequence]!;

        switch (ack.status) {
          case ChangeStatus.applied:
          case ChangeStatus.superseded:
            if (ack.status == ChangeStatus.applied &&
                entry.kind != SyncChangeKind.delete &&
                adapter.ref.serverManagedColumns.isNotEmpty &&
                ack.serverRow == null) {
              await journal.releaseMaybeApplied(
                entry,
                const TransientFailure(
                  'transport omitted serverRow for server-managed columns',
                ),
                _now,
                countFailure: false,
              );
              failed++;
              stop = true;
              _emit(
                TransportContractViolation(
                  at: _now,
                  message:
                      'Applied ack for ${entry.entity} is missing '
                      'serverRow, but the entity declares server-managed '
                      'columns.',
                ),
              );
              break;
            }
            if (ack.serverRow != null && entry.kind != SyncChangeKind.delete) {
              try {
                await adapter.applyRemoteRow(db, ack.serverRow!);
              } catch (error) {
                _emit(
                  SyncRowRejected(
                    at: _now,
                    entity: adapter.ref.table,
                    message: 'Invalid serverRow in ack: $error',
                  ),
                );
              }
            }
            await journal.ack(entry);
            pushed++;
            _emit(
              ChangePushed(
                at: _now,
                entity: entry.entity,
                keyJson: entry.keyJson,
                kind: entry.kind,
                payload: _payloadOf(entry),
              ),
            );

          case ChangeStatus.rejected:
            final failure = ack.failure;
            if (failure == null) {
              await journal.releaseMaybeApplied(
                entry,
                const TransientFailure('rejected ack without a failure'),
                _now,
                countFailure: false,
              );
              failed++;
              stop = true;
              _emit(
                TransportContractViolation(
                  at: _now,
                  message: 'Rejected ack without a SyncFailure',
                ),
              );
              break;
            }

            if (failure is AuthFailure) {
              await journal.releaseMaybeApplied(
                entry,
                failure,
                _now,
                countFailure: false,
              );
              failed++;
              stop = true;
              _lastError = failure.message;
              _emit(AuthRequired(at: _now, error: failure));
              _setStatus(SyncStatus.authRequired);
            } else if (failure is RevisionConflict) {
              if (failure.serverRow != null) {
                await adapter.applyRemoteRow(db, failure.serverRow!);
              }
              await journal.ack(entry);
              pushed++;
              _emit(
                ConflictResolved(
                  at: _now,
                  entity: entry.entity,
                  keyJson: entry.keyJson,
                  serverWon: true,
                ),
              );
            } else if (failure is TransientFailure || failure is RateLimited) {
              final next = _retryAt(entry, failure);
              if (_honorsDeliveryCertainty && failure.certainty == DeliveryCertainty.notSent) {
                final newer = await journal.releaseNotSent(
                  entry,
                  failure,
                  next,
                );
                if (newer != null) {
                  await _promoteEntry(adapter, newer);
                }
              } else {
                await journal.releaseMaybeApplied(
                  entry,
                  failure,
                  next,
                  countFailure: false,
                );
              }
              failed++;
              _emit(
                RetryScheduled(
                  at: _now,
                  entity: entry.entity,
                  keyJson: entry.keyJson,
                  nextAttemptAt: next,
                  failure: failure,
                ),
              );
              stop = true;
            } else {
              final failures = entry.failures + 1;
              if (failures >= options.maxAttempts) {
                await journal.park(entry, failure);
                parked++;
                _emit(
                  ChangeParked(
                    at: _now,
                    entity: entry.entity,
                    keyJson: entry.keyJson,
                    failure: failure,
                    payload: _payloadOf(entry),
                  ),
                );
                await _promoteNextAfterPark(adapter, entry);
                stop = true;
              } else {
                final next = _retryAt(entry, failure);
                await journal.releaseMaybeApplied(
                  entry,
                  failure,
                  next,
                  countFailure: true,
                );
                failed++;
                stop = true;
                _emit(
                  RetryScheduled(
                    at: _now,
                    entity: entry.entity,
                    keyJson: entry.keyJson,
                    nextAttemptAt: next,
                    failure: failure,
                  ),
                );
              }
            }
        }
      }
    });

    return _DrainStats(
      pushed: pushed,
      failed: failed,
      parked: parked,
      stop: stop,
    );
  }

  Future<_ConflictOutcome> _resolveConflict(
    SyncEntityBase adapter,
    List<Object?> parts,
    Map<String, Object?> row,
  ) async {
    final entries = await journal.entriesForKey(adapter.ref.table, parts);
    if (entries.isEmpty) {
      await adapter.applyRemoteRow(db, row);
      return const _ConflictOutcome(applied: true, conflicts: 0);
    }

    final localEntry = entries.first;
    final policy = options.conflictPolicy;
    final keyJson = adapter.keyJsonOfParts(parts);

    _emit(
      ConflictDetected(
        at: _now,
        entity: adapter.ref.table,
        keyJson: keyJson,
        policy: policy.toString(),
      ),
    );

    var applied = false;
    var serverWon = false;

    switch (policy) {
      case ServerWins():
        await adapter.applyRemoteRow(db, row);
        await journal.deleteOutboxForKey(adapter.ref.table, parts);
        applied = true;
        serverWon = true;

      case ClientWins():
        break;

      case NewestWins():
        final localJson = localEntry.row ?? await adapter.readLocalByParts(db, parts);
        final localTs = localJson == null ? null : adapter.updatedAtFromJson(localJson);
        final remoteTs = adapter.updatedAtFromJson(row);
        serverWon = localTs == null || remoteTs == null || !localTs.isAfter(remoteTs);
        if (serverWon) {
          await adapter.applyRemoteRow(db, row);
          await journal.deleteOutboxForKey(adapter.ref.table, parts);
          applied = true;
        }

      case ManualConflicts():
        await journal.openConflict(
          entity: adapter.ref.table,
          keyParts: parts,
          local: localEntry.row ?? await adapter.readLocalByParts(db, parts),
          remote: row,
          localStatus: localEntry.state,
        );
    }

    _emit(
      ConflictResolved(
        at: _now,
        entity: adapter.ref.table,
        keyJson: keyJson,
        serverWon: serverWon,
      ),
    );

    return _ConflictOutcome(applied: applied, conflicts: 1);
  }

  Future<void> _promoteEntry(SyncEntityBase adapter, OutboxEntry entry) async {
    if (!options.promoteDependentUpdates) return;
    if (entry.kind != SyncChangeKind.update) return;

    final parts = (jsonDecode(entry.keyJson) as List).cast<Object?>();
    final row = await adapter.readLocalByParts(db, parts);
    if (row == null) {
      await journal.park(
        entry,
        const PermanentFailure('base row no longer exists'),
      );
      _emit(
        ChangeParked(
          at: _now,
          entity: entry.entity,
          keyJson: entry.keyJson,
          failure: const PermanentFailure('base row no longer exists'),
          payload: _payloadOf(entry),
        ),
      );
      return;
    }

    await journal.promoteToUpsert(entry.sequence, row);
    _emit(
      ChangePromoted(at: _now, entity: entry.entity, keyJson: entry.keyJson),
    );
  }

  Future<void> _promoteNextAfterPark(
    SyncEntityBase adapter,
    OutboxEntry parkedEntry,
  ) async {
    final next = await journal.nextPendingForKey(
      parkedEntry.entity,
      parkedEntry.keyHash,
    );
    if (next != null) {
      await _promoteEntry(adapter, next);
    }
  }

  Future<void> _maintenance() async {
    await journal.purgeTombstones();
    final bytes = await journal.outboxBytes();
    if (bytes > options.maxOutboxBytes) {
      _emit(
        OutboxPressure(at: _now, bytes: bytes, limit: options.maxOutboxBytes),
      );
    }
  }

  DateTime _retryAt(OutboxEntry entry, SyncFailure failure) {
    final delay = failure.retryAfter ?? options.backoff.delayFor(entry.failures);
    return _now.add(delay);
  }

  // ── Cursor capability checks ──────────────────────────────────────────────

  /// Maps a cursor to the capability kind an adapter must advertise.
  static CursorKind _cursorKindOf(SyncCursor cursor) => switch (cursor) {
    OpaqueCursor() => CursorKind.opaque,
    KeysetCursor() => CursorKind.keyset,
  };

  /// Whether [transport] advertises support for [cursor]'s kind.
  bool _supportsCursor(SyncCursor cursor) => transport.capabilities.cursors.contains(_cursorKindOf(cursor));

  String _unsupportedCursorMessage(
    String entity,
    SyncCursor cursor, {
    required bool stored,
  }) {
    final kind = _cursorKindOf(cursor);
    final advertised = transport.capabilities.cursors.map((k) => k.name).toList()..sort();
    final source = stored ? 'a stored journal cursor' : 'PullPage.nextCursor';
    return '$source for $entity is a ${kind.name} cursor, but the transport '
        'does not advertise CursorKind.${kind.name} (advertised: '
        '${advertised.isEmpty ? 'none' : advertised.join(', ')}).';
  }

  // ── Lifecycle helpers ─────────────────────────────────────────────────────

  /// Row or delta carried by [entry], or `null` unless payloads are enabled.
  ///
  /// Returns a fresh map so listeners cannot mutate engine state through it.
  Map<String, Object?>? _payloadOf(OutboxEntry entry) {
    if (!options.emitPayloads) return null;
    final source = entry.kind == SyncChangeKind.update ? entry.delta : entry.row;
    return source == null ? null : Map<String, Object?>.of(source);
  }

  void _emit(SyncEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  /// Replays buffered open-time warnings to the first [events] listener.
  ///
  /// Broadcast controllers drop events added before a listener exists, and
  /// [open] raises warnings before callers can subscribe. This delivers them
  /// once, to the first subscriber.
  void _flushOpenEvents() {
    if (_openEventsFlushed) return;
    _openEventsFlushed = true;
    final buffered = List<SyncEvent>.of(_openEventBuffer);
    _openEventBuffer.clear();
    for (final event in buffered) {
      _emit(event);
    }
  }

  void _setStatus(SyncStatus status) {
    _status = status;
    if (!_statusController.isClosed) _statusController.add(status);
  }

  /// Subscribes to the session once validation has passed.
  ///
  /// Also reconciles a change that fired during `open()`: `open` awaits
  /// validation, lease recovery and cascade detection before attaching, and a
  /// broadcast [SyncSession.userIdChanges] delivers nothing with no listener.
  /// Re-reading [SyncSession.userId] here catches that window and runs the
  /// `purgeOnUserChange` path, which would otherwise be skipped and leave the
  /// previous user's unsynced writes queued under the new session.
  Future<void> _attachSession() async {
    _sessionSub = session.userIdChanges.listen(_onUserChanged);
    final current = session.userId;
    if (current != _lastUser) {
      _lastUser = current;
      if (options.purgeOnUserChange) await purge();
    }
  }

  /// Tears down an instance that [open] constructed but will not return.
  ///
  /// A failed [open] leaves the caller no handle, so any live listener or open
  /// controller would be unreachable. Cancelling the session listener prevents
  /// a later user switch from purging durable sync state through this orphan.
  Future<void> _abortOpen() async {
    if (_disposed) return;
    _disposed = true;
    await _sessionSub?.cancel();
    _sessionSub = null;
    _debounce?.cancel();
    _debounce = null;
    if (!_events.isClosed) await _events.close();
    if (!_statusController.isClosed) await _statusController.close();
  }

  void _onUserChanged(String? userId) {
    if (!options.purgeOnUserChange) return;
    if (userId == _lastUser) return;
    _lastUser = userId;
    unawaited(purge());
  }

  void _scheduleAutoDrain() {
    if (!options.autoDrain) return;
    _debounce?.cancel();
    _debounce = Timer(options.autoDrainDebounce, () {
      unawaited(
        drain().catchError((Object error) {
          _lastError = error.toString();
          return const SyncReport();
        }),
      );
    });
  }

  // ── Open-time validation and observability ────────────────────────────────

  /// Runs validation that needs a constructed instance, reporting failures on
  /// the instance's own streams before rethrowing.
  ///
  /// The public [open] contract is unchanged: callers still see a typed error.
  /// The difference is that callers already listening on [events],
  /// [statusStream] or [UniversalSync.openEvents] can observe it, and
  /// [status] reflects [SyncStatus.schemaError] rather than staying `idle`.
  Future<void> _validateOpen() async {
    try {
      if (options.validateSchema) await schema.validate();
      await _validateEntities();
    } on SyncSchemaMismatch catch (error) {
      _reportSchemaFailure(error.toString());
      rethrow;
    } on SyncCapabilityMismatch catch (error) {
      // A capability gap is not a schema error, so it does not set
      // schemaError, but it is still observable before open() rethrows.
      _lastError = error.toString();
      final event = TransportContractViolation(at: _now, message: error.toString());
      _emit(event);
      _openEventsController.add(event);
      rethrow;
    }
  }

  /// Checks every registered entity against capabilities and physical columns.
  Future<void> _validateEntities() async {
    final capabilities = transport.capabilities;
    for (final entity in entities) {
      if (entity.ref.serverManagedColumns.isNotEmpty && !capabilities.serverTimestamps) {
        throw SyncCapabilityMismatch(
          entity: entity.ref.table,
          requirement: 'server timestamps (server-managed columns are declared)',
        );
      }
      if (entity.expectedColumns.isNotEmpty) {
        await _validateEntityColumns(db, entity);
      }
    }
  }

  /// Records a schema validation failure on every observable channel and sets
  /// the status, without throwing.
  void _reportSchemaFailure(String message) {
    _lastError = message;
    final event = SyncSchemaMismatchEvent(at: _now, message: message);
    _emit(event);
    _openEventsController.add(event);
    _openStatusController.add(SyncStatus.schemaError);
    _setStatus(SyncStatus.schemaError);
  }

  /// Warns about `ON DELETE CASCADE` foreign keys involving synced tables.
  ///
  /// A cascade runs inside SQLite and bypasses the typed facade, so the delete
  /// never reaches the outbox and is never pushed (PLAN §7). Detection is
  /// best-effort: PRAGMA failures are tolerated, and the declared action is
  /// reported even when `PRAGMA foreign_keys` is off (the catalog still
  /// reports it; only enforcement is skipped).
  Future<void> _detectCascadeWarnings() async {
    // SQLite table names are case-insensitive, and `PRAGMA foreign_key_list`
    // echoes the referenced name exactly as it was written in the child's DDL.
    // Key by lower-case spelling so `REFERENCES Tasks(id)` against a registered
    // `tasks` table is still detected, and keep the registered spelling to
    // report, so consumers keyed on `entity.ref.table` match.
    final syncedByLower = {for (final entity in entities) entity.ref.table.toLowerCase(): entity.ref.table};
    bool isSynced(String name) => syncedByLower.containsKey(name.toLowerCase());
    final warnings = <SyncSchemaWarning>[];
    final seen = <String>{};

    void add({
      required String table,
      required String owner,
      required ForeignKeyRef fk,
      required bool inbound,
    }) {
      // `owner` is the table that declares the constraint, so two different
      // child tables referencing the same synced table stay distinct. Compare
      // case-insensitively, since the same table may be spelled differently.
      final dedupe = '${owner.toLowerCase()}|${fk.referencedTable.toLowerCase()}|${fk.fromColumn}';
      if (!seen.add(dedupe)) return;
      // For an outbound cascade the "other" table is the one the synced table
      // points at. For an inbound cascade it is the declaring child table, so
      // `table` and `referencedTable` stay distinct and the child is named.
      final other = inbound ? owner : fk.referencedTable;
      final direction = inbound
          ? 'deleting a row in "$table" cascades into "$owner"'
          : 'deleting a row cascaded from "$other"';
      warnings.add(
        SyncSchemaWarning(
          at: _now,
          table: table,
          referencedTable: other,
          action: fk.onDelete,
          message:
              'Table "$table" participates in ON DELETE CASCADE ($direction). '
              'Cascade deletes bypass the sync facade, so they never reach the '
              'outbox and will not be pushed. Delete through the typed facade '
              'or remove the cascade.',
        ),
      );
    }

    // Outbound: the synced table declares the cascade to another table. Iterate
    // the registered spellings; PRAGMA resolves the name case-insensitively.
    for (final table in syncedByLower.values) {
      for (final fk in await _safeForeignKeys(table)) {
        if (fk.cascadesOnDelete) {
          add(table: table, owner: table, fk: fk, inbound: false);
        }
      }
    }

    // Inbound: another table cascades into a synced table. SQLite does not
    // index this direction, so scan every non-synced table's foreign keys.
    for (final owner in await _allTableNames()) {
      if (isSynced(owner)) continue;
      for (final fk in await _safeForeignKeys(owner)) {
        if (fk.cascadesOnDelete && isSynced(fk.referencedTable)) {
          add(
            // Report the registered spelling, not the child's spelling.
            table: syncedByLower[fk.referencedTable.toLowerCase()]!,
            owner: owner,
            fk: fk,
            inbound: true,
          );
        }
      }
    }

    if (warnings.isEmpty) return;
    _schemaWarnings = List.unmodifiable(warnings);
    for (final warning in warnings) {
      if (!_openEventsFlushed) _openEventBuffer.add(warning);
      _openEventsController.add(warning);
    }
  }

  Future<List<ForeignKeyRef>> _safeForeignKeys(String table) async {
    try {
      return await schema.foreignKeysOf(table);
    } catch (_) {
      // PRAGMA foreign_key_list is unavailable or the table vanished between
      // the name scan and this call; skip rather than fail open().
      return const [];
    }
  }

  Future<List<String>> _allTableNames() async {
    try {
      final rows = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'table' "
            "AND name NOT LIKE 'sqlite_%'",
          )
          .get();
      return [for (final row in rows) row.read<String>('name')];
    } catch (_) {
      return const [];
    }
  }

  static Future<void> _validateEntityColumns(
    GeneratedDatabase db,
    SyncEntityBase entity,
  ) async {
    final rows = await db.customSelect('PRAGMA table_info(${quoteIdentifier(entity.ref.table)})').get();
    final actual = rows.map((row) => row.read<String>('name')).toSet();
    final missing = entity.expectedColumns.where((c) => !actual.contains(c)).toSet();
    if (missing.isNotEmpty) {
      throw SyncSchemaMismatch(
        table: entity.ref.table,
        missing: missing,
        actual: actual,
      );
    }
  }
}

final class _DrainStats {
  const _DrainStats({
    this.pushed = 0,
    this.failed = 0,
    this.parked = 0,
    this.stop = false,
  });

  final int pushed;
  final int failed;
  final int parked;
  final bool stop;
}

final class _ConflictOutcome {
  const _ConflictOutcome({required this.applied, required this.conflicts});

  final bool applied;
  final int conflicts;
}

/// Resumable bootstrap position: the first row still needing an upsert.
final class _BootstrapProgress {
  const _BootstrapProgress(this.entity, this.after);

  /// Table whose upload was interrupted.
  final String entity;

  /// Primary-key sort key of the last row already enqueued, or `null` to start
  /// at the first row of [entity].
  final String? after;
}
