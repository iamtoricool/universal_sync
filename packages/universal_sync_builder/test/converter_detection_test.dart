import 'package:build/build.dart';
import 'package:build_test/build_test.dart';
import 'package:test/test.dart';
import 'package:universal_sync_builder/universal_sync_builder.dart';

/// Tests [converterColumns], which decides whether a column's wire kind is
/// unknown because a type converter owns its encoding.
///
/// These need real resolved `package:drift` types, so they run through
/// `resolveSources` rather than the synthetic `testBuilder` asset graph.
void main() {
  Future<Set<(String, String)>> detect(String source) async {
    return resolveSources(
      {'universal_sync_builder|lib/db.dart': source},
      (resolver) async {
        final library = await resolver.libraryFor(
          AssetId('universal_sync_builder', 'lib/db.dart'),
        );
        final database = library.classes.firstWhere((c) => c.name == 'Db');
        return converterColumns(resolver, [database]);
      },
      readAllSourcesFromFilesystem: true,
    );
  }

  test('detects map(), withConverter() and enum columns; not plain columns', () async {
    final found = await detect(_tables);

    // Converter columns, in all three shapes.
    expect(found, contains(('Items', 'mapped')));
    expect(found, contains(('Items', 'converted')));
    expect(found, contains(('Items', 'kind')));

    // ...except the ordinary columns, which must keep their row-type kind.
    expect(found, isNot(contains(('Items', 'id'))));
    expect(found, isNot(contains(('Items', 'plain'))));
  });
}

const _tables = '''
import 'package:drift/drift.dart';

enum Status { open, done }

class Items extends Table {
  TextColumn get id => text()();
  IntColumn get plain => integer()();

  // Row type String, but the converter owns the wire shape.
  TextColumn get mapped => text().map(const _Slug())();

  // Row type int, but the converter owns the wire shape.
  IntColumn get converted => GeneratedColumn<int>(
    'converted', 'items', false,
    type: DriftSqlType.int, requiredDuringInsert: true,
  ).withConverter<int>(const _Weigh());

  TextColumn get kind => textEnum<Status>()();

  @override
  Set<Column> get primaryKey => {id};
}

@DriftDatabase(tables: [Items])
class Db extends GeneratedDatabase {
  Db(super.executor);
  @override
  Iterable<TableInfo<Table, dynamic>> get allTables => const [];
  @override
  int get schemaVersion => 1;
}

final class _Slug extends TypeConverter<String, String> {
  const _Slug();
  @override
  String fromSql(String f) => f;
  @override
  String toSql(String v) => v;
}

final class _Weigh extends TypeConverter<int, int> {
  const _Weigh();
  @override
  int fromSql(int f) => f;
  @override
  int toSql(int v) => v;
}
''';
