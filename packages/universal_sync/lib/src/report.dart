/// Aggregate result of a drain or pull cycle.
final class SyncReport {
  const SyncReport({
    this.pushed = 0,
    this.failed = 0,
    this.parked = 0,
    this.pulled = 0,
    this.conflicts = 0,
    this.coalesced = 0,
    this.cancelled = 0,
    this.elapsed = Duration.zero,
  });

  final int pushed;
  final int failed;
  final int parked;
  final int pulled;
  final int conflicts;
  final int coalesced;
  final int cancelled;
  final Duration elapsed;

  bool get isEmpty => pushed == 0 && failed == 0 && parked == 0 && pulled == 0 && conflicts == 0;

  @override
  String toString() =>
      'SyncReport(pushed: $pushed, failed: $failed, '
      'parked: $parked, pulled: $pulled, conflicts: $conflicts, '
      'coalesced: $coalesced, cancelled: $cancelled, elapsed: $elapsed)';
}

/// Current engine activity, suitable for building an offline/sync indicator.
enum SyncStatus { idle, draining, pulling, offline, authRequired, schemaError }

/// Snapshot of queue health for diagnostics and bug reports.
final class SyncDiagnostics {
  const SyncDiagnostics({
    required this.pending,
    required this.inflight,
    required this.tombstones,
    required this.conflicts,
    required this.parked,
    required this.outboxBytes,
    required this.installId,
    required this.schemaVersion,
    required this.lastError,
    this.pragmas = const {},
    this.warnings = const [],
  });

  final int pending;
  final int inflight;
  final int tombstones;
  final int conflicts;
  final int parked;
  final int outboxBytes;
  final String installId;
  final int schemaVersion;
  final String? lastError;

  /// Values reported by the database's own `PRAGMA` statements, keyed by the
  /// pragma name (`journal_mode`, `synchronous`, `foreign_keys`,
  /// `busy_timeout`). A pragma the database refuses to report is omitted.
  final Map<String, String> pragmas;

  /// Actionable configuration warnings derived from [pragmas].
  ///
  /// Empty when the database is configured the way this package recommends.
  /// Each entry is a full sentence an app can log or surface in a bug report.
  final List<String> warnings;

  /// Warnings implied by [pragmas].
  ///
  /// Durability of the outbox inherits the app's PRAGMAs, so a database that
  /// is not in WAL mode, that runs with `synchronous=OFF`, or that has no
  /// busy timeout (`busy_timeout`) risks lost or corrupt sync state across
  /// crashes and concurrent isolates.
  static List<String> warningsFor(Map<String, String> pragmas) {
    final warnings = <String>[];
    final journalMode = pragmas['journal_mode']?.toLowerCase();
    if (journalMode != null && journalMode != 'wal') {
      warnings.add(
        'journal_mode is "$journalMode"; WAL is recommended so the outbox '
        'survives crashes and concurrent readers do not block the drainer.',
      );
    }
    final synchronous = int.tryParse(pragmas['synchronous'] ?? '');
    if (synchronous != null && synchronous < 1) {
      warnings.add(
        'synchronous is OFF; a crash can lose acknowledged outbox writes. '
        'NORMAL (WAL) or FULL is recommended.',
      );
    }
    final foreignKeys = pragmas['foreign_keys'];
    if (foreignKeys != null && foreignKeys != '1') {
      warnings.add(
        'foreign_keys is disabled; foreign-key cascades into synced tables '
        'will not be enforced by SQLite, so their deletes never reach the '
        'outbox.',
      );
    }
    final busyTimeout = int.tryParse(pragmas['busy_timeout'] ?? '');
    if (busyTimeout != null && busyTimeout <= 0) {
      warnings.add(
        'busy_timeout is 0; concurrent isolates can fail a write immediately '
        'with SQLITE_BUSY instead of waiting. A non-zero timeout is '
        'recommended.',
      );
    }
    return warnings;
  }

  @override
  String toString() =>
      'SyncDiagnostics(pending: $pending, '
      'inflight: $inflight, tombstones: $tombstones, conflicts: $conflicts, '
      'parked: $parked, outboxBytes: $outboxBytes)';
}
