# Wire protocol

This document is the contract between `universal_sync` and a
`SyncTransport` implementation. Adapter packages must follow it exactly; the
engine validates what it can and reports `TransportContractViolation` otherwise.

## Rows

- A row is a JSON object keyed by **SQL column names** (`updated_at`, not
  `updatedAt`).
- `DateTime` → ISO-8601 UTC string; `Uint8List` → base64; enums → name
  (`enumName`) or index (`enumIndex`); `null` stays `null`.
- Pull pages contain **full rows** (all non-generated columns). Partial rows are
  a protocol error: applying them would null out local columns.
- Push payloads omit `SyncEntityRef.serverManagedColumns`.

### Entity descriptor

`SyncTransport` receives a `SyncEntityRef` for the entity it is working on, so
adapters never type table or column names by hand:

```dart
final class SyncEntityRef {
  final String table;                                  // SQL table name
  final List<String> primaryKey;                       // ordered, composite-ready
  final String? updatedAtColumn;
  final String? ownerColumn;
  final String? deletedAtColumn;
  final Map<String, SyncColumnKind> columns;           // wire kind per column
  final Set<String> serverManagedColumns;              // omitted from push
}
```

`columns` maps each **SQL column name** to the kind of value it carries on the
wire. Generated adapters populate it from the Drift schema; hand-written
adapters may leave it empty, and absent entries simply carry no kind hint.
`columns` is descriptive metadata only — it is deliberately excluded from
`SyncEntityRef` equality and hashing, so two adapters for the same entity
compare equal regardless of how they were authored.

For the avoidance of doubt, `SyncEntityRef` equality and hashing compare
`table`, `updatedAtColumn`, `ownerColumn` and `deletedAtColumn` — the fields
the engine routes on. `primaryKey`, `columns` and `serverManagedColumns` do not
participate, so two refs to the same table compare equal even if an adapter
declares its keys or metadata differently.

The v1 code generator emits these kinds, matching the Drift column types it
supports:

| Drift column | `SyncColumnKind` | Wire value |
|---|---|---|
| `TextColumn` | `text` | JSON string |
| `IntColumn` | `integer` | JSON number (integer) |
| `RealColumn` | `real` | JSON number (double) |
| `BoolColumn` | `boolean` | JSON boolean |
| `DateTimeColumn` | `dateTime` | ISO-8601 UTC string |

`blob`, `enumName`, `enumIndex` and `json` exist on the enum for hand-written
adapters and future generator support, but the v1 generator does not emit them:
blob columns already fail generation with a diagnostic, and enum/converter
columns are not yet mapped. Treat any kind you do not recognise as opaque and
pass the value through unchanged.

## Push

`SyncTransport.push(PushBatch)` receives changes for exactly one entity,
ordered by local sequence.

```dart
final class SyncChange {
  final int sequence;                 // ack correlation
  final SyncChangeKind kind;          // upsert | update | delete
  final String idempotencyKey;        // '<installId>:<sequence>'
  final Map<String, Object?> key;     // primary-key columns, always present
  final Map<String, Object?> row;     // full after-image (upsert)
  final Map<String, Object?>? delta;  // changed columns only (update)
}
```

Rules:

1. `upsert`, `update` and `delete` must be idempotent. A retried `delete` for a
   missing row is `ChangeAck.applied`, never an error.
2. Adapters dedupe on `(entity, idempotencyKey)` when the backend allows it.
3. Return one `ChangeAck` per change. Missing, duplicated or unknown sequences
   are a contract violation; the engine releases the batch and retries.
4. `ChangeAck.applied` must include `serverRow` for entities that declare
   server-managed columns. `serverRow` is written back locally.
5. `ChangeStatus.superseded` means the server already holds a newer state for
   the record; the engine drops the change without error.
6. Failures are mapped to the sealed `SyncFailure` hierarchy. Never throw
   strings or backend exceptions through the contract.

### Delivery certainty

`SyncFailure.certainty` tells the engine whether the request may have been
applied:

- `DeliveryCertainty.notSent` — provably never reached the server (offline,
  DNS, connection refused, rate limited before processing). The change stays
  coalescible, so an airplane-mode create/update/delete can collapse to a
  single request.
- `DeliveryCertainty.maybeApplied` (default) — timeout, reset after write, 5xx.
  The change becomes immutable and replays as-is.

Misreporting `notSent` can drop an update. Only report it when the adapter can
prove nothing was delivered, and only after advertising
`deliveryCertainty: true`; without that capability the engine ignores the field
and takes the `maybeApplied` path.

## Pull

`SyncTransport.pull(PullPageRequest)` returns one page:

```dart
final class PullPage {
  final List<Map<String, Object?>> rows;   // full after-images
  final List<List<Object?>> deletedKeys;   // PK value lists of tombstones
  final SyncCursor? nextCursor;
  final bool hasMore;                      // true → engine requests again
}
```

- Cursors are opaque strings (`OpaqueCursor`) or a keyset of
  `(updatedAt, key)` (`KeysetCursor`). The engine persists them and never
  derives one from the device clock.
- If `hasMore` is true, `nextCursor` must be non-null.
- Deletes must be reported through `deletedKeys`; the engine records a remote
  tombstone even when the row is absent locally.
- Rows must be ordered consistently with the cursor so a page boundary cannot
  skip a row. For keyset cursors, break ties on the primary key.
- The response must be stable enough that replaying a page is harmless; the
  engine applies pages idempotently.

## Capabilities

```dart
final class SyncTransportCapabilities {
  final bool serverTimestamps;
  final bool tombstones;
  final bool idempotency;
  final bool atomicMultiEntity;   // reserved, see below
  final bool deliveryCertainty;
  final Set<CursorKind> cursors;
}
```

Each flag is read by the engine; none are advisory-only:

- **`serverTimestamps`** is checked at `UniversalSync.open()` against every
  registered entity. Declaring server-managed columns on a transport without it
  throws `SyncCapabilityMismatch`.
- **`deliveryCertainty`** decides whether `notSent` failures are believed. When
  `true`, a `notSent` `TransientFailure`/`RateLimited` keeps the outbox row
  coalescible. When `false` (the default) the engine treats *every* failure as
  `maybeApplied`: the row becomes immutable and replays as-is. Adapters must
  advertise `true` before they may return `notSent` and benefit from
  coalescing.
- **`cursors`** is validated at pull time, not at `open()`. Before sending a
  cursor restored from the journal the engine checks its kind against this set;
  it also checks a non-null `PullPage.nextCursor`. A kind that is missing emits
  `TransportContractViolation` naming the entity, the cursor kind and the
  advertised kinds, and the pull loop stops for that entity without throwing.
  A null `nextCursor` is always accepted.
- **`tombstones`** and **`idempotency`** describe backend behavior the engine
  relies on but cannot observe; declaring them truthfully keeps pull deletes and
  retries correct.
- **`atomicMultiEntity`** is reserved for future use. The engine sends one
  entity per `push` request, so advertising `true` changes nothing yet:
  `pushMany` is not called and multi-entity atomicity is not available.

## Adapter checklist

1. Map backend/HTTP errors to `AuthFailure`, `ForbiddenFailure`, `RateLimited`,
   `TransientFailure`, `RevisionConflict`, `PermanentFailure` or
   `UnknownFailure` — never string matching in the engine.
2. Update the backend revision/`updated_at` server-side and echo the applied row.
3. Keep a tombstone or change-log table so deletes and equal timestamps are
   representable.
4. Honour the batch size and byte budget supplied by the engine.
5. Run `runTransportContractSuite` from
   [`universal_sync_conformance`](../../universal_sync_conformance) against your
   implementation. It is the executable home for these expectations;
   `FakeTransport` in `lib/testing.dart` remains the reference implementation.
