import 'contract/change.dart';
import 'contract/failures.dart';

/// Lifecycle event emitted by the engine.
sealed class SyncEvent {
  const SyncEvent({required this.at});

  final DateTime at;
}

final class DrainStarted extends SyncEvent {
  const DrainStarted({required super.at});
}

final class DrainCompleted extends SyncEvent {
  const DrainCompleted({
    required super.at,
    required this.pushed,
    required this.failed,
  });

  final int pushed;
  final int failed;
}

final class ChangePushed extends SyncEvent {
  const ChangePushed({
    required super.at,
    required this.entity,
    required this.keyJson,
    required this.kind,
    this.payload,
  });

  final String entity;
  final String keyJson;
  final SyncChangeKind kind;

  /// Row or delta that was pushed, populated only when
  /// [SyncOptions.emitPayloads] is enabled. A `delete` carries no row, so its
  /// payload is always `null`.
  final Map<String, Object?>? payload;
}

final class ChangeCoalesced extends SyncEvent {
  const ChangeCoalesced({
    required super.at,
    required this.entity,
    required this.keyJson,
    this.kind,
    this.payload,
  });

  final String entity;
  final String keyJson;

  /// The effective kind stored on the merged outbox row after coalescing.
  ///
  /// This is not the kind the caller requested: an `update` merged into a
  /// pending `delete` coalesces to `delete`. Consumers can distinguish
  /// upsert/update/delete from the event even when [payload] is null because
  /// payloads are disabled or the merged change is a delete.
  final SyncChangeKind? kind;

  /// Row or delta that was merged into the outbox entry, populated only when
  /// [SyncOptions.emitPayloads] is enabled. A coalesced `delete` carries no
  /// row, so its payload is always `null`.
  final Map<String, Object?>? payload;
}

final class ChangeCancelled extends SyncEvent {
  const ChangeCancelled({
    required super.at,
    required this.entity,
    required this.keyJson,
  });

  final String entity;
  final String keyJson;
}

final class ChangeParked extends SyncEvent {
  const ChangeParked({
    required super.at,
    required this.entity,
    required this.keyJson,
    required this.failure,
    this.payload,
  });

  final String entity;
  final String keyJson;
  final SyncFailure failure;

  /// Row or delta that was parked, populated only when
  /// [SyncOptions.emitPayloads] is enabled. A parked `delete` carries no row,
  /// so its payload is always `null`.
  final Map<String, Object?>? payload;
}

final class ChangePromoted extends SyncEvent {
  const ChangePromoted({
    required super.at,
    required this.entity,
    required this.keyJson,
  });

  final String entity;
  final String keyJson;
}

final class RetryScheduled extends SyncEvent {
  const RetryScheduled({
    required super.at,
    required this.entity,
    required this.keyJson,
    required this.nextAttemptAt,
    required this.failure,
  });

  final String entity;
  final String keyJson;
  final DateTime nextAttemptAt;
  final SyncFailure failure;
}

final class RowsPulled extends SyncEvent {
  const RowsPulled({
    required super.at,
    required this.entity,
    required this.rowCount,
    required this.hadMore,
  });

  final String entity;
  final int rowCount;
  final bool hadMore;
}

final class ConflictDetected extends SyncEvent {
  const ConflictDetected({
    required super.at,
    required this.entity,
    required this.keyJson,
    required this.policy,
  });

  final String entity;
  final String keyJson;
  final String policy;
}

final class ConflictResolved extends SyncEvent {
  const ConflictResolved({
    required super.at,
    required this.entity,
    required this.keyJson,
    required this.serverWon,
  });

  final String entity;
  final String keyJson;
  final bool serverWon;
}

final class AuthRequired extends SyncEvent {
  const AuthRequired({required super.at, required this.error});

  final Object error;
}

final class OfflineDetected extends SyncEvent {
  const OfflineDetected({required super.at, required this.error});

  final Object error;
}

final class OutboxPressure extends SyncEvent {
  const OutboxPressure({
    required super.at,
    required this.bytes,
    required this.limit,
  });

  final int bytes;
  final int limit;
}

final class TransportContractViolation extends SyncEvent {
  const TransportContractViolation({required super.at, required this.message});

  final String message;
}

final class SyncRowRejected extends SyncEvent {
  const SyncRowRejected({
    required super.at,
    required this.entity,
    required this.message,
  });

  final String entity;
  final String message;
}

/// Emitted at `open()` when validation fails, before `open()` rethrows the
/// typed error. Lets callers observe the failure on the streams they already
/// started listening to, even though no instance is returned.
final class SyncSchemaMismatchEvent extends SyncEvent {
  const SyncSchemaMismatchEvent({required super.at, required this.message});

  final String message;
}

/// Emitted at `open()` when a synced table participates in an `ON DELETE
/// CASCADE` foreign key.
///
/// Cascade deletes run inside SQLite and bypass the typed facade, so they never
/// reach the outbox and are never pushed. This is a warning, not a failure:
/// `open()` still succeeds and the entity stays usable.
final class SyncSchemaWarning extends SyncEvent {
  const SyncSchemaWarning({
    required super.at,
    required this.table,
    required this.message,
    this.referencedTable,
    this.action,
  });

  /// The synced table the warning is about.
  final String table;

  /// Human-readable explanation and remediation.
  final String message;

  /// The other table involved in the foreign key, when detectable.
  final String? referencedTable;

  /// `on_delete` action reported by `PRAGMA foreign_key_list`.
  final String? action;
}
