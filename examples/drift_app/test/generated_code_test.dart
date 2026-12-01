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

  test('converter columns are never assigned a wire kind', () {
    final source = File('lib/db.usync.dart').readAsStringSync();
    // `slug` is a text().map(...) column whose row type is String; the
    // converter is erased from the declared type, so it must stay unkinded.
    expect(source, isNot(contains('db.activities.slug.name: SyncColumnKind')));
    // `weight` is integer().map(...) with an int row type; it must not
    // inherit SyncColumnKind.integer.
    expect(source, isNot(contains('db.activities.weight.name: SyncColumnKind')));
    // `late final` fields induce synthetic getters. `mapped` would otherwise
    // become integer and `state` (textEnum) would become text.
    expect(source, isNot(contains('db.activities.mapped.name: SyncColumnKind')));
    expect(source, isNot(contains('db.activities.state.name: SyncColumnKind')));
    // All are still mapped for encode/decode, so the columns are not dropped.
    for (final column in ['slug', 'weight', 'mapped', 'state']) {
      expect(source, contains("db.activities.$column.name: '$column'"));
    }
  });
}
