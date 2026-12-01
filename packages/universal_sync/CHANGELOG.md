# Changelog

## Unreleased

### Added

- `SyncEntityRef.columns` carries the wire kind per SQL column (`SyncColumnKind`),
  so adapters never hand-map Drift types. Descriptive metadata only: it is
  excluded from `SyncEntityRef` equality and hashing.
- `UniversalSync.logout()` as an explicit alias for `purge(localData: true)`.
- **`ON DELETE CASCADE` detection at `open()`**: every registered entity's
  `PRAGMA foreign_key_list` is inspected in both directions (a synced table that
  cascades out, and another table that cascades into a synced table). Each hit
  raises the new `SyncSchemaWarning` event on the engine's `events` stream and
  is also available synchronously via `schemaWarnings`. Detection is advisory
  and never fails `open()`; it reports a declared cascade even when
  `PRAGMA foreign_keys` is off (the catalog still lists the action, only
  enforcement is skipped).
- **Open-time observability**: schema and capability validation now runs after
  the engine instance is constructed. On a `SyncSchemaMismatch` the instance
  sets `SyncStatus.schemaError`, emits `SyncSchemaMismatchEvent`, and then
  `open()` rethrows the typed error as before. Because `open()` returns no
  instance on failure, the failure is also published on the new static
  `UniversalSync.openEvents` / `UniversalSync.openStatus` streams so a startup
  indicator can observe it.
- **`emitPayloads` wiring**: `ChangePushed`, `ChangeCoalesced` and
  `ChangeParked` carry an optional `payload` map. It is populated from the
  outbox row/delta only when `SyncOptions.emitPayloads` is `true` (default
  `false`), matching PLAN §5.6's "never row payloads unless `emitPayloads`".
  `ChangeCancelled` (create+delete) carries no payload because no row exists.
  `ChangeCoalesced` also exposes the effective merged `kind`.

## 0.1.0 — MVP

First working release of the Drift-native sync core.

- **Contracts**: `SyncTransport` + `SyncTransportCapabilities`, typed
  `PushBatch`/`SyncChange`/`PushOutcome`/`ChangeAck`, `PullPageRequest` /
  `PullPage`, sealed `SyncCursor` (`OpaqueCursor`, `KeysetCursor`), sealed
  `SyncFailure` with delivery certainty and JSON round-tripping, injectable
  `SyncClock`/`SyncSession`.
- **Schema**: package-owned `us_meta`, `us_outbox`, `us_cursors`,
  `us_tombstones`, `us_conflicts`, `us_dead_letters`, installed transactionally
  into the consumer's database with version checks and column validation.
- **Journal**: coalescing (create+update, update+update, create+delete →
  delete), delivery-certainty release, per-key head-of-line ordering, atomic
  claim, supersede-on-ack, dead letters, tombstone lifecycle, cursors.
- **Engine**: single-flight `drain`, batched/paginated `pull`, conflict
  policies (`newestWins`, `serverWins`, `clientWins`, manual), durable
  conflicts with resolution, typed events, status/diagnostics, recovery at
  `open()`, bootstrap policies, purge/retry/discard.
- **Typed write facade**: `create`, `save`, `patch`, `remove`, `saveAll`,
  `removeMany`, `markDirty`, `find`, `watch`, `query` — all atomic with the
  outbox inside one Drift transaction.
- **Code generation**: `@Syncable` / `@SyncDatabase` via
  `universal_sync_builder`, generating typed `SyncEntity` descriptors,
  `db.syncEntities`, `sync.<table>` extensions and `openSync(...)`.
- **Testing utilities**: `FakeTransport`, `SyncTestHarness`.
- **Docs**: README, protocol, guarantees, adapter guide, testing guide.
- **Tests**: 176 tests, 99.2% line coverage (generated schema excluded),
  model-based offline convergence / replay / crash suites, and 8 negative
  builder fixtures wired into CI.

### Known gaps (next milestones)

- Reconcile mode, isolate runner, background scheduling hooks (roadmap P6).
- Backend adapters (intentionally separate packages, e.g.
  `universal_sync_supabase`).
- `pushConcurrency` / `pullConcurrency` are accepted but currently run
  sequentially.
