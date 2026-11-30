# universal_sync_conformance

Executable conformance suite for [`universal_sync`](../universal_sync)
`SyncTransport` adapters.

Backends live in separate packages. This package lets an adapter author prove
that a transport obeys the [wire protocol](../universal_sync/doc/protocol.md)
without re-deriving the rules from scratch.

## Usage

```yaml
dependencies:
  universal_sync: ^0.1.0      # the adapter itself implements SyncTransport
dev_dependencies:
  test: ^1.33.0
  universal_sync_conformance: ^0.1.0
```

`universal_sync` is a regular dependency because an adapter defines
`SyncTransport`, `PushOutcome` and `SyncFailure` from it; the conformance suite
is a dev-only concern.

```dart
// test/conformance_test.dart
import 'package:universal_sync/universal_sync.dart';
import 'package:universal_sync_conformance/universal_sync_conformance.dart';

void main() {
  runTransportContractSuite(
    createTransport: MyBackendTransport.new,
    entities: [
      ConformanceEntity(
        ref: SyncEntityRef(
          table: 'tasks',
          primaryKey: const ['id'],
          updatedAtColumn: 'updated_at',
          serverManagedColumns: const {'updated_at'},
        ),
        row: const {'id': 'placeholder', 'title': 'Write tests', 'done': false},
        delta: const {'title': 'Write conformance tests'},
      ),
    ],
  );
}
```

```bash
dart test test/conformance_test.dart
```

Each case receives a **fresh transport**, so a failure points at one rule and
cases cannot leak state into each other. The suite skips cases a transport
cannot serve based on its advertised `SyncTransportCapabilities` (for example
`idempotency` or `atomicMultiEntity`), with a readable skip reason. Pass a
custom `skip:` set to skip by case name.

Prefer no `package:test`? Call `transportContractCases(...)` and run the
returned `ConformanceCase`s with your own runner. Each case throws
`TestFailure` on failure, so plain try/catch works too.

## What it checks

| Case | Rule |
|---|---|
| push returns exactly one ack per change | acks correlate 1:1 with sequences |
| upsert is idempotent and last write wins | replaying an upsert keeps one row |
| update merges the delta | `delta` merges into the stored row |
| update of a missing row is acknowledged, never thrown | `applied` or `rejected` + `SyncFailure` |
| delete of a missing row is applied | protocol rule: not-found ⇒ `applied` |
| delete removes the row and reports it in pull | `deletedKeys` carries the tombstone |
| pull returns full rows | every pushed column comes back |
| pull paginates without skipping or duplicating | cursors progress, keys are seen once |
| applied ack echoes serverRow for server-managed columns | `serverRow` present and complete |
| idempotency replay does not duplicate | dedupe on `(entity, idempotencyKey)` |
| pushMany matches push | one `PushOutcome` per entity, all applied |
| close is idempotent | double `close()` is safe |

## Provider-agnostic notes

- Provide at least one entity per shape you support: single/composite keys,
  string/int keys, and any entity with `serverManagedColumns`.
- `row` must contain every primary-key column even though the suite rewrites
  the key values; the type of each key column decides the generated key type.
- Do not include `serverManagedColumns` in `row`; the backend owns them.
- Reachability, credentials and backend features such as RLS are outside the
  suite's scope. Run it against a throwaway backend or local emulator.

## License

MIT — see [LICENSE](LICENSE).
