import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('generated output matches the committed golden', () {
    final actual = File('lib/db.usync.dart').readAsStringSync();
    final golden = File('test/goldens/db.usync.dart').readAsStringSync();
    expect(actual, golden);
  });

  test('the generated file is wired into the public API', () {
    final source = File('lib/db.usync.dart').readAsStringSync();
    expect(source, contains('SyncTable<Tasks, Task, String> get tasks'));
    expect(source, contains('List<SyncEntityBase> get syncEntities'));
    expect(source, contains('Future<UniversalSync<AppDatabase>> openSync('));
    // Drift's own naming annotations must be honoured, not re-pluralized.
    expect(source, contains('SyncEntity<Activities, Activity, String>'));
  });

  test('the generated file emits a wire kind per column', () {
    final source = File('lib/db.usync.dart').readAsStringSync();
    for (final kind in [
      'SyncColumnKind.text',
      'SyncColumnKind.integer',
      'SyncColumnKind.boolean',
      'SyncColumnKind.dateTime',
    ]) {
      expect(source, contains(kind), reason: 'missing $kind');
    }
    expect(source, contains('db.tasks.done.name: SyncColumnKind.boolean'));
    expect(source, contains('db.tasks.updatedAt.name: SyncColumnKind.dateTime'));
  });
}
