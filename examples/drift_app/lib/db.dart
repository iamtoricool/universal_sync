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
/// It also carries converter and enum columns whose *row* types are plain
/// `String`/`int`. The generator must not emit a wire kind for any of them,
/// because the converter (or the enum encoding) — not the row type — decides
/// the wire shape.
///
/// Both declaration styles are covered, since drift accepts both:
/// * expression getters (`TextColumn get slug => text().map(...)()`), where
///   drift erases the converter from the declared type; and
/// * `late final` fields, where the field induces a synthetic getter and only
///   the *variable* declaration resolves to an AST node.
@DataClassName('Activity', companion: 'ActivityCompanion')
@Syncable(key: #id)
class Activities extends Table {
  TextColumn get id => text()();
  TextColumn get label => text()();
  TextColumn get slug => text().map(const _SlugConverter())();

  IntColumn get weight => integer().map(const _WeightConverter())();

  // `late final` field form: drift's own tests use this style. Both must stay
  // unkinded even though their row types are int and String.
  late final IntColumn mapped = integer().map(const _WeightConverter())();
  late final TextColumn state = textEnum<ActivityState>()();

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

/// Enum stored as its name; like a converter, its wire shape is not the row
/// type, so it must stay unkinded.
enum ActivityState { draft, published }

/// Row type `int`, SQL type `int`, but scaled on the way in and out. It must
/// stay unkinded even though `int` would otherwise map to
/// `SyncColumnKind.integer`.
final class _WeightConverter extends TypeConverter<int, int> {
  const _WeightConverter();

  @override
  int fromSql(int fromDb) => fromDb;

  @override
  int toSql(int value) => value * 100;
}

@SyncDatabase()
@DriftDatabase(tables: [Tasks, Notes, Activities])
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  @override
  int get schemaVersion => 1;
}
