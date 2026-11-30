# Changelog

## 0.1.0

Initial release.

- `runTransportContractSuite` registers the executable transport contract as
  `test()` cases against any `SyncTransport` factory.
- `transportContractCases` exposes the same expectations for custom runners.
- Cases cover ack completeness and correlation, upsert/update/delete
  semantics, tombstones, idempotency, full-row pulls, cursor pagination,
  server-managed columns, `pushMany`, and idempotent `close`.
- Capability-driven skips for cases a transport legitimately cannot serve.
