import 'package:drift/drift.dart';
import 'package:universal_sync/universal_sync.dart';

part 'db.g.dart';

@Syncable(
  key: #id,
  updatedAt: #updatedAt,
  owner: #userId,
  serverManagedColumns: [#updatedAt],
)
class Tasks extends Table {
  TextColumn get id => text()();
  TextColumn get title => text()();
  BoolColumn get done => boolean().withDefault(const Constant(false))();
  TextColumn get userId => text().nullable()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column> get primaryKey => {id};
}

/// A second synced table without timestamps/owner, an int key and a renamed
/// SQL column, to exercise the generator's variant paths.
@Syncable(key: #id)
class Notes extends Table {
  IntColumn get id => integer().autoIncrement()();
  TextColumn get body => text().named('note_body')();

  @override
  Set<Column> get primaryKey => {id};
}

/// Drift's own `@DataClassName` must win over the generator's pluralizer:
/// `Activities` would otherwise become `Activitie`.
///
/// It also carries a `.map()` converter column whose *row* type is `String`:
/// the generator must not emit a wire kind for it, because the converter — not
/// the row type — decides the wire shape. Drift erases the converter from the
/// declared type (`text().map(...)()` is a plain `Column<String>`), so the
/// generator detects it from the resolved getter AST instead.
@DataClassName('Activity', companion: 'ActivityCompanion')
@Syncable(key: #id)
class Activities extends Table {
  TextColumn get id => text()();
  TextColumn get label => text()();
  TextColumn get slug => text().map(const _SlugConverter())();

  @override
  Set<Column> get primaryKey => {id};
}

/// Row type `String`, SQL type `String`, but opaquely transformed — the
/// generator cannot see through the converter and must leave it unkinded.
final class _SlugConverter extends TypeConverter<String, String> {
  const _SlugConverter();

  @override
  String fromSql(String fromDb) => fromDb;

  @override
  String toSql(String value) => value.trim().toLowerCase();
}

@SyncDatabase()
@DriftDatabase(tables: [Tasks, Notes, Activities])
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  @override
  int get schemaVersion => 1;
}
