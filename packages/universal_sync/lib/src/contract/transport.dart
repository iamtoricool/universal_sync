import 'change.dart';
import 'pull.dart';

/// What a transport implementation supports. Cross-checked by the engine.
///
/// `open()` validates [serverTimestamps] against registered entities; the pull
/// loop validates [cursors] per stored and returned cursor; the drain consults
/// [deliveryCertainty] before trusting a `notSent` failure. See
/// `doc/protocol.md#capabilities`.
final class SyncTransportCapabilities {
  const SyncTransportCapabilities({
    this.serverTimestamps = false,
    this.tombstones = false,
    this.idempotency = false,
    this.atomicMultiEntity = false,
    this.deliveryCertainty = false,
    this.cursors = const {CursorKind.opaque, CursorKind.keyset},
  });

  /// The backend echoes the applied row, including server timestamps.
  final bool serverTimestamps;

  /// The backend reports deletions during pull.
  final bool tombstones;

  /// The backend dedupes `(entity, idempotencyKey)`.
  final bool idempotency;

  /// Reserved for future use.
  ///
  /// A `true` value promises that [SyncTransport.pushMany] applies every batch
  /// atomically, but the engine does not call [SyncTransport.pushMany] yet: it
  /// sends one entity per request through [SyncTransport.push]. Advertising
  /// `true` therefore changes nothing today. Implement
  /// [SyncTransport.pushMany] when you rely on this flag, so the eventual
  /// wiring is already correct.
  final bool atomicMultiEntity;

  /// The adapter can distinguish [DeliveryCertainty.notSent] from
  /// `maybeApplied`.
  ///
  /// Only a transport that advertises `true` has its `notSent` failures taken
  /// at face value. For `false` (the default) the engine treats every failure
  /// as `maybeApplied`: the row becomes immutable and replays as-is.
  final bool deliveryCertainty;

  /// Cursor kinds the backend can resume from.
  ///
  /// Checked twice per pull: a cursor restored from the journal is not sent,
  /// and a returned [PullPage.nextCursor] is not persisted, when its kind is
  /// missing here. Both cases emit `TransportContractViolation`.
  final Set<CursorKind> cursors;
}

/// Thrown at `open()` when a transport cannot satisfy a registered entity.
class SyncCapabilityMismatch implements Exception {
  const SyncCapabilityMismatch({
    required this.entity,
    required this.requirement,
  });

  final String entity;
  final String requirement;

  @override
  String toString() =>
      'SyncCapabilityMismatch: entity "$entity" requires '
      '$requirement, which the transport does not advertise.';
}

/// The contract every backend adapter package implements.
///
/// Extend this class to inherit the [pushMany] and [close] defaults.
abstract base class SyncTransport {
  const SyncTransport();

  SyncTransportCapabilities get capabilities;

  Future<PushOutcome> push(PushBatch batch);

  Future<PullPage> pull(PullPageRequest request);

  /// Default implementation loops [push]. Override when the backend can apply
  /// multiple entities atomically.
  ///
  /// Reserved for future use: the engine does not call this yet. It claims
  /// outbox rows per entity and sends one entity per [push] request, chunked by
  /// `SyncOptions.maxBatchBytes`; a single `Map` keyed by entity cannot express
  /// that per-entity chunking. Overriding this is safe but currently inert, and
  /// `SyncTransportCapabilities.atomicMultiEntity` only documents the intent
  /// for the eventual wiring.
  Future<Map<SyncEntityRef, PushOutcome>> pushMany(
    List<PushBatch> batches,
  ) async {
    final results = <SyncEntityRef, PushOutcome>{};
    for (final batch in batches) {
      results[batch.entity] = await push(batch);
    }
    return results;
  }

  /// Release sockets/clients. Never closes the consumer's database.
  Future<void> close() async {}
}
