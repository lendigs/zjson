//! `zjson` — эргономичная и быстрая библиотека для работы с JSON на Zig 0.17.1
//! без сторонних зависимостей, спроектированная с соблюдением RFC 8259.
//!
//! Подключение:
//! ```zig
//! const json = @import("zjson");
//! ```
//!
//! ## Быстрый старт
//! ```zig
//! const User = struct {
//!     name: []const u8,
//!     age: u8,
//!     admin: bool = false,
//!     email: ?[]const u8 = null,
//! };
//!
//! const user = try json.parse(User, allocator, "{\"name\":\"Max\",\"age\":18}");
//! defer user.deinit();
//!
//! const text = try json.stringify(allocator, user.value);
//! defer allocator.free(text);
//! ```
//!
//! ## Модель владения памятью
//! - По умолчанию (`AllocationStrategy.copy_strings`) все строки копируются во встроенный
//!   `ArenaAllocator` внутри `Parsed(T)` или `Document`. Исходную JSON-строку можно освободить
//!   сразу после парсинга; всё дерево освобождается одним вызовом `defer result.deinit();`.
//! - В режиме zero-copy (`ParseOptions{ .allocation = .borrow_strings }`) неэкранированные строки
//!   заимствуются напрямую из входного буфера. Вызывающий код ОБЯЗАН сохранять входной буфер
//!   живым и неизменным до вызова `deinit()`.
//! - Потоковые и файловые функции всегда принудительно копируют строки (`.copy_strings`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const naming_mod = @import("naming.zig");
const options_mod = @import("options.zig");
const diag_mod = @import("diagnostics.zig");
const parser_mod = @import("parser.zig");
const path_mod = @import("path.zig");
const pointer_mod = @import("pointer.zig");
const value_mod = @import("value.zig");
const serializer_mod = @import("serializer.zig");
const reflection_mod = @import("reflection.zig");
const file_mod = @import("file.zig");
const stream_mod = @import("stream.zig");
const lines_mod = @import("lines.zig");

// -----------------------------------------------------------------------------
// Публичные типы и настройки
// -----------------------------------------------------------------------------

pub const NamingStrategy = naming_mod.NamingStrategy;
pub const ParseOptions = options_mod.ParseOptions;
pub const ExtractOptions = options_mod.ExtractOptions;
pub const StringifyOptions = options_mod.StringifyOptions;
pub const LoadOptions = options_mod.LoadOptions;
pub const SaveOptions = options_mod.SaveOptions;
pub const FileModifyOptions = options_mod.FileModifyOptions;
pub const StreamOptions = options_mod.StreamOptions;
pub const LinesOptions = options_mod.LinesOptions;
pub const AppendLineOptions = options_mod.AppendLineOptions;
pub const MergeOptions = options_mod.MergeOptions;
pub const DuplicateKeyBehavior = options_mod.DuplicateKeyBehavior;
pub const AllocationStrategy = options_mod.AllocationStrategy;
pub const EnumFormat = options_mod.EnumFormat;
pub const ArrayMergeStrategy = options_mod.ArrayMergeStrategy;
pub const EmptyLineBehavior = options_mod.EmptyLineBehavior;
pub const InvalidLineBehavior = options_mod.InvalidLineBehavior;

pub const ParseError = diag_mod.ParseError;
pub const ExtractError = diag_mod.ExtractError;
pub const StringifyError = diag_mod.StringifyError;
pub const PathError = diag_mod.PathError;
pub const PointerError = diag_mod.PointerError;
pub const PatchError = diag_mod.PatchError;
pub const AccessError = value_mod.AccessError;
pub const MutateError = value_mod.MutateError;
pub const LoadError = file_mod.LoadError;
pub const SaveError = file_mod.SaveError;
pub const GetFileError = file_mod.GetFileError;
pub const FileModifyError = file_mod.FileModifyError;
pub const StreamError = stream_mod.StreamError;
pub const LinesError = lines_mod.LinesError;
pub const AppendLineError = lines_mod.AppendLineError;

pub const ErrorKind = diag_mod.ErrorKind;
pub const ValueKind = diag_mod.ValueKind;
pub const Diagnostics = diag_mod.Diagnostics;
pub const PatchDiagnostics = diag_mod.PatchDiagnostics;

pub const Parsed = reflection_mod.Parsed;
pub const Document = value_mod.Document;
pub const Value = value_mod.Value;
pub const ValueType = value_mod.ValueType;
pub const Object = value_mod.Object;
pub const Array = value_mod.Array;
pub const Writer = serializer_mod.Writer;
pub const Formatter = serializer_mod.Formatter;
pub const Parser = parser_mod.Parser;
pub const StreamParser = stream_mod.StreamParser;
pub const ArrayIterator = stream_mod.ArrayIterator;
pub const LinesIterator = lines_mod.LinesIterator;

// -----------------------------------------------------------------------------
// Типизированный парсинг и сериализация
// -----------------------------------------------------------------------------

/// Десериализует JSON-строку в указанный тип Zig со строгими настройками RFC 8259.
///
/// Автоматически поддерживает вложенные и анонимные структуры, кортежи, optional,
/// enum, tagged union, массивы, срезы, указатели, векторы и неуправляемые коллекции
/// (`std.ArrayList`, `std.StringHashMapUnmanaged`, `std.StringArrayHashMapUnmanaged`).
///
/// Аргументы:
/// - `T` — целевой тип.
/// - `allocator` — аллокатор, передаваемый во встроенную арену `Parsed(T)`.
/// - `source` — исходный текст JSON в кодировке UTF-8.
///
/// Возвращает владеющий `Parsed(T)`. Освобождается одним вызовом `deinit()`.
/// В режиме по умолчанию (`.copy_strings`) результат не зависит от времени жизни `source`.
///
/// Возможные ошибки: `ParseError` (синтаксис, UTF-8, суррогаты, типы, переполнение, дубликаты, OOM).
///
/// Пример:
/// ```zig
/// const User = struct { name: []const u8, age: u8, admin: bool = false };
/// const user = try json.parse(User, allocator, "{\"name\":\"Max\",\"age\":18}");
/// defer user.deinit();
/// ```
pub fn parse(
    comptime T: type,
    allocator: Allocator,
    source: []const u8,
) ParseError!Parsed(T) {
    return reflection_mod.parseFromSlice(T, allocator, source, .{});
}

/// Десериализует JSON-строку в `Parsed(T)` с пользовательскими настройками `ParseOptions`.
///
/// Поддерживает выбор `naming`, `duplicate_keys`, `ignore_unknown_fields`, комментарии,
/// завершающие запятые, `diagnostics` и zero-copy режим (`allocation = .borrow_strings`).
///
/// ВАЖНО: при `allocation = .borrow_strings` вызывающий код обязан сохранять `source` живым
/// до вызова `deinit()`.
///
/// Пример:
/// ```zig
/// const User = struct { first_name: []const u8 };
/// const user = try json.parseWith(User, allocator, "{\"firstName\":\"Max\"}", .{
///     .naming = .camel_case,
/// });
/// defer user.deinit();
/// ```
pub fn parseWith(
    comptime T: type,
    allocator: Allocator,
    source: []const u8,
    options: ParseOptions,
) ParseError!Parsed(T) {
    return reflection_mod.parseFromSlice(T, allocator, source, options);
}

/// Совместимый синоним `parseWith`.
pub const parseWithOptions = parseWith;

/// Инкрементально читает JSON из `*std.Io.Reader` и десериализует в `Parsed(T)`.
///
/// Не загружает весь входной поток в память. Все строки принудительно копируются в арену
/// результата, поэтому буфер `reader` можно перезаписывать сразу после возврата.
///
/// Возможные ошибки: `StreamError` (`ParseError` и ошибки чтения из `reader`).
pub fn parseFromReader(
    comptime T: type,
    allocator: Allocator,
    reader: *Io.Reader,
    options: ParseOptions,
) StreamError!Parsed(T) {
    return stream_mod.parseFromReader(T, allocator, reader, .{ .parse = options });
}

/// Инкрементальный парсинг из `*std.Io.Reader` с явными `StreamOptions` (`buffer_size`, `max_token_bytes`).
///
/// Использует фиксированный буфер чтения `buffer_size` и не загружает весь поток в память.
/// Все строки принудительно копируются в арену результата (`Parsed(T)`).
///
/// Аргументы:
/// - `T` — целевой тип.
/// - `allocator` — аллокатор для внутреннего буфера парсера и результата `Parsed(T)`.
/// - `reader` — входной поток `*std.Io.Reader`.
/// - `options` — настройки потокового чтения и парсинга.
///
/// Возвращает `Parsed(T)`. После использования вызовите `defer res.deinit();`.
/// Возможные ошибки: `StreamError` (`ParseError` и ошибки чтения из `reader`).
pub fn parseFromReaderWith(
    comptime T: type,
    allocator: Allocator,
    reader: *Io.Reader,
    options: StreamOptions,
) StreamError!Parsed(T) {
    return stream_mod.parseFromReader(T, allocator, reader, options);
}

/// Сериализует любое поддерживаемое значение Zig (или `Value` / `Document`) в компактную JSON-строку.
///
/// Возвращает `[]u8`, принадлежащий вызывающему коду. Освобождайте через `allocator.free(slice)`.
/// Отклоняет `NaN`/`±Infinity` (`error.InvalidFloat`) и невалидный UTF-8 (`error.InvalidUtf8`).
///
/// Пример:
/// ```zig
/// const s = try json.stringify(allocator, .{ .name = "Max", .age = 18 });
/// defer allocator.free(s);
/// // s == "{\"name\":\"Max\",\"age\":18}"
/// ```
pub fn stringify(allocator: Allocator, value: anytype) StringifyError![]u8 {
    return serializer_mod.stringifyAlloc(allocator, value, .{});
}

/// Сериализует значение в читаемый многострочный JSON с отступом 2 пробела.
///
/// Возвращаемая строка принадлежит вызывающему коду и освобождается через `allocator.free(slice)`.
/// Возможные ошибки: `StringifyError` (`InvalidFloat`, `InvalidUtf8`, `OutOfMemory`).
///
/// Пример:
/// ```zig
/// const s = try json.stringifyPretty(allocator, .{ .host = "127.0.0.1", .port = 8080 });
/// defer allocator.free(s);
/// // {
/// //   "host": "127.0.0.1",
/// //   "port": 8080
/// // }
/// ```
pub fn stringifyPretty(allocator: Allocator, value: anytype) StringifyError![]u8 {
    return serializer_mod.stringifyAlloc(allocator, value, .{ .pretty = true });
}

/// Сериализует значение с пользовательскими настройками `StringifyOptions`
/// (`pretty`, `indent_size`, `sort_keys`, `skip_null`, `skip_default`, `escape_unicode`, `enum_format`, `naming`).
///
/// Возвращаемая строка принадлежит вызывающему коду и освобождается через `allocator.free(slice)`.
/// Возможные ошибки: `StringifyError`.
///
/// Пример:
/// ```zig
/// const s = try json.stringifyWith(allocator, .{ .first_name = "Max", .note = null }, .{
///     .naming = .camel_case,
///     .skip_null = true,
/// });
/// defer allocator.free(s);
/// // {"firstName":"Max","note":null} (skip_null действует на поля структур с optional)
/// ```
pub fn stringifyWith(
    allocator: Allocator,
    value: anytype,
    options: StringifyOptions,
) StringifyError![]u8 {
    return serializer_mod.stringifyAlloc(allocator, value, options);
}

/// Совместимый синоним `stringifyWith`.
pub const stringifyWithOptions = stringifyWith;

/// Потоково сериализует `value` напрямую в `*std.Io.Writer` без создания полной строки в памяти.
///
/// При `options.sort_keys == true` объекты/словари до 64 ключей сортируются на стеке без аллокаций;
/// для больших динамических объектов без аллокатора используется безаллокационный O(N²) проход.
pub fn writeToWriter(
    writer: *Io.Writer,
    value: anytype,
    options: StringifyOptions,
) StringifyError!void {
    return serializer_mod.writeValue(writer, value, options, null);
}

/// Потоково сериализует `value` в `*std.Io.Writer` с аллокатором для быстрой сортировки больших словарей.
pub fn writeToWriterAlloc(
    writer: *Io.Writer,
    value: anytype,
    options: StringifyOptions,
    allocator: Allocator,
) StringifyError!void {
    return serializer_mod.writeValue(writer, value, options, allocator);
}

/// Возвращает адаптер `Formatter`, позволяющий выводить JSON через `std.fmt` (`{f}`).
///
/// Не выделяет память (для `sort_keys` на динамических объектах > 64 ключей использует O(N²) проход).
/// Ошибки сериализации транслируются в `error.WriteFailed`.
///
/// Пример:
/// ```zig
/// std.debug.print("{f}\n", .{json.fmt(.{ .ok = true }, .{})});
/// // {"ok":true}
/// ```
pub fn fmt(value: anytype, options: StringifyOptions) Formatter(@TypeOf(value)) {
    return .{ .value = value, .options = options };
}

// -----------------------------------------------------------------------------
// Извлечение, валидация по типу и частичное обновление структур
// -----------------------------------------------------------------------------

/// Извлекает значение типа `T` по пути `path_str` без построения полного дерева `Value`.
///
/// Не интересующие поля и элементы пропускаются без материализации.
/// По умолчанию проверяется синтаксис всего JSON-документа до конца.
/// Для скалярных типов без аллокаций используйте `extractScalar`.
///
/// Возвращает `Parsed(T)`. После использования вызовите `defer res.deinit();`.
///
/// Пример:
/// ```zig
/// const host = try json.extract([]const u8, allocator, source, "server.host");
/// defer host.deinit();
/// ```
pub fn extract(
    comptime T: type,
    allocator: Allocator,
    source: []const u8,
    path_str: []const u8,
) ExtractError!Parsed(T) {
    return reflection_mod.extractFromSlice(T, allocator, source, path_str, .{});
}

/// Извлекает значение типа `T` по пути `path_str` с настройками `ExtractOptions`.
///
/// При `options.validate_full = false` разбор останавливается сразу после извлечения цели
/// (быстрее, но оставшаяся часть документа после цели не валидируется).
pub fn extractWith(
    comptime T: type,
    allocator: Allocator,
    source: []const u8,
    path_str: []const u8,
    options: ExtractOptions,
) ExtractError!Parsed(T) {
    return reflection_mod.extractFromSlice(T, allocator, source, path_str, options);
}

/// Извлекает скалярное значение `T` (не требующее heap-аллокаций) по пути `path_str` с 0 аллокаций.
///
/// При передаче типа, требующего аллокации (строка, срез, коллекция), возвращает `@compileError`.
///
/// Пример:
/// ```zig
/// const port = try json.extractScalar(u16, source, "server.port");
/// ```
pub fn extractScalar(
    comptime T: type,
    source: []const u8,
    path_str: []const u8,
) ExtractError!T {
    return reflection_mod.extractScalarFromSlice(T, source, path_str, .{});
}

/// Вариант `extractScalar` с настройками `ExtractOptions`.
pub fn extractScalarWith(
    comptime T: type,
    source: []const u8,
    path_str: []const u8,
    options: ExtractOptions,
) ExtractError!T {
    return reflection_mod.extractScalarFromSlice(T, source, path_str, options);
}

/// Клонирует структуру `base` в новую арену и обновляет её полями из частичного JSON-объекта `source`.
///
/// Отсутствующие поля сохраняют значения из `base`. Явный `null` присваивает `null` optional-полям
/// и возвращает `error.TypeMismatch` для обязательных полей. Исходный `base` не изменяется.
///
/// Возвращает `Parsed(T)`. После использования вызовите `defer updated.deinit();`.
pub fn update(
    comptime T: type,
    allocator: Allocator,
    base: T,
    source: []const u8,
) ParseError!Parsed(T) {
    return reflection_mod.updateFromSlice(T, allocator, base, source, .{});
}

/// Вариант `update` с пользовательскими настройками `ParseOptions`.
pub fn updateWith(
    comptime T: type,
    allocator: Allocator,
    base: T,
    source: []const u8,
    options: ParseOptions,
) ParseError!Parsed(T) {
    return reflection_mod.updateFromSlice(T, allocator, base, source, options);
}

/// Транзакционно обновляет скалярную структуру по указателю `*T` без heap-аллокаций.
///
/// При любой ошибке исходное значение `*target` остаётся полностью неизменным.
/// Для типов со строками/срезами/коллекциями используйте `json.update` или `parsed.update`.
///
/// Пример:
/// ```zig
/// const Config = struct { port: u16 = 8080, debug: bool = false };
/// var cfg = Config{};
/// try json.updateScalar(&cfg, "{\"debug\":true}", .{});
/// // cfg.port == 8080, cfg.debug == true
/// ```
pub fn updateScalar(
    target: anytype,
    source: []const u8,
    options: ParseOptions,
) ParseError!void {
    return reflection_mod.updateScalarFromSlice(target, source, options);
}

/// Проверяет, соответствует ли JSON-строка `source` типу Zig `T`, без материализации и без аллокаций.
///
/// Для типов с кастомными `jsonParse`/`jsonParseFromValue` используйте `validateAsAlloc`.
///
/// Пример:
/// ```zig
/// const User = struct { name: []const u8, age: u8 };
/// const ok = json.matches(User, "{\"name\":\"Max\",\"age\":18}"); // true
/// ```
pub fn matches(comptime T: type, source: []const u8) bool {
    return reflection_mod.matches(T, source, .{});
}

/// Вариант `matches` с пользовательскими настройками `ParseOptions`.
pub fn matchesWith(comptime T: type, source: []const u8, options: ParseOptions) bool {
    return reflection_mod.matches(T, source, options);
}

/// Строго валидирует JSON-строку `source` на соответствие типу `T` без аллокаций и материализации.
///
/// При ошибке заполняет `options.diagnostics` (строка, столбец, смещение, путь, ожидаемый и фактический типы).
/// Если `T` (или вложенный тип) определяет кастомный `jsonParse`/`jsonParseFromValue`,
/// выдаёт `@compileError` — используйте `validateAsAlloc`.
pub fn validateAs(
    comptime T: type,
    source: []const u8,
    options: ParseOptions,
) ParseError!void {
    return reflection_mod.validateAs(T, source, options);
}

/// Валидирует JSON-строку `source` на соответствие типу `T`, поддерживая кастомные хуки десериализации.
pub fn validateAsAlloc(
    comptime T: type,
    allocator: Allocator,
    source: []const u8,
    options: ParseOptions,
) ParseError!void {
    return reflection_mod.validateAsAlloc(T, allocator, source, options);
}

// -----------------------------------------------------------------------------
// Динамический JSON
// -----------------------------------------------------------------------------

/// Разбирает JSON-строку в динамический владеющий `Document` со строгими настройками RFC 8259.
///
/// Все строки и контейнеры выделяются во встроенном `ArenaAllocator` документа.
/// В режиме по умолчанию (`.copy_strings`) исходный `source` можно освободить сразу после вызова.
/// Освобождается одним вызовом `defer doc.deinit();`.
///
/// Возможные ошибки: `ParseError`.
///
/// Пример:
/// ```zig
/// var doc = try json.parseValue(allocator, "{\"name\":\"Max\",\"age\":18}");
/// defer doc.deinit();
/// const name = try doc.getAs([]const u8, "name"); // "Max"
/// ```
pub fn parseValue(allocator: Allocator, source: []const u8) ParseError!Document {
    return parseValueWith(allocator, source, .{});
}

/// Разбирает JSON-строку в динамический `Document` с пользовательскими настройками `ParseOptions`.
pub fn parseValueWith(
    allocator: Allocator,
    source: []const u8,
    options: ParseOptions,
) ParseError!Document {
    var parser = try Parser.init(source, options);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const root = try Value.parseValue(&parser, arena.allocator());
    try parser.expectEnd();
    return .{
        .arena = arena,
        .root = root,
    };
}

/// Совместимый синоним `parseValueWith`.
pub const parseValueWithOptions = parseValueWith;

/// Инкрементально читает JSON из `*std.Io.Reader` в динамический `Document`.
pub fn parseValueFromReader(
    allocator: Allocator,
    reader: *Io.Reader,
    options: ParseOptions,
) StreamError!Document {
    return stream_mod.parseValueFromReader(allocator, reader, .{ .parse = options });
}

/// Инкрементальное чтение `Document` из `*std.Io.Reader` с явными `StreamOptions`.
pub fn parseValueFromReaderWith(
    allocator: Allocator,
    reader: *Io.Reader,
    options: StreamOptions,
) StreamError!Document {
    return stream_mod.parseValueFromReader(allocator, reader, options);
}

/// Конвертирует динамический `Value` в типизированный `Parsed(T)`.
pub fn fromValue(
    comptime T: type,
    allocator: Allocator,
    value: Value,
    options: ParseOptions,
) ParseError!Parsed(T) {
    return reflection_mod.parseFromValue(T, allocator, value, options);
}

/// Конвертирует любое поддерживаемое значение Zig в владеющий динамический `Document`.
pub fn toValue(allocator: Allocator, value: anytype) MutateError!Document {
    return Document.init(allocator, value);
}

// -----------------------------------------------------------------------------
// Потоковая обработка массивов и JSON Lines / NDJSON
// -----------------------------------------------------------------------------

/// Создаёт потоковый итератор элементов большого JSON-массива с ограниченной памятью
/// (не зависит от длины всего потока; пропорциональна `buffer_size` и размеру крупнейшего элемента/токена).
///
/// После использования вызовите `defer iter.deinit();`.
pub fn iterate(
    comptime T: type,
    allocator: Allocator,
    reader: *Io.Reader,
) StreamError!ArrayIterator(T) {
    return ArrayIterator(T).init(allocator, reader, .{});
}

/// Создаёт потоковый итератор большого JSON-массива с пользовательскими настройками `StreamOptions`.
pub fn iterateWith(
    comptime T: type,
    allocator: Allocator,
    reader: *Io.Reader,
    options: StreamOptions,
) StreamError!ArrayIterator(T) {
    return ArrayIterator(T).init(allocator, reader, options);
}

/// Создаёт потоковый итератор записей JSON Lines / NDJSON с ограниченной памятью
/// (не зависит от длины всего потока; пропорциональна `buffer_size` и размеру крупнейшей строки/записи).
///
/// Поддерживает десериализацию в пользовательские структуры и `Value`.
/// После использования вызовите `defer it.deinit();`.
pub fn lines(
    comptime T: type,
    allocator: Allocator,
    reader: *Io.Reader,
) Allocator.Error!LinesIterator(T) {
    return LinesIterator(T).init(allocator, reader, .{});
}

/// Создаёт итератор JSON Lines с пользовательскими настройками `LinesOptions`.
pub fn linesWith(
    comptime T: type,
    allocator: Allocator,
    reader: *Io.Reader,
    options: LinesOptions,
) Allocator.Error!LinesIterator(T) {
    return LinesIterator(T).init(allocator, reader, options);
}

/// Записывает одно компактное значение JSON и `'\n'` в поток `writer` (NDJSON).
pub const writeLine = lines_mod.writeLine;
/// Вариант `writeLine` с пользовательскими настройками (`pretty` принудительно `false`).
pub const writeLineWith = lines_mod.writeLineWith;
/// Дописывает одну запись в конец файла JSON Lines без загрузки всего файла в память.
pub const appendLine = lines_mod.appendLine;
/// Вариант `appendLine` с пользовательскими настройками `AppendLineOptions`.
pub const appendLineWith = lines_mod.appendLineWith;

// -----------------------------------------------------------------------------
// Валидация, форматирование, минификация, diff, patch, merge, clone, compare
// -----------------------------------------------------------------------------

/// Возвращает `true`, если `source` — синтаксически корректный JSON по RFC 8259 (0 аллокаций).
///
/// Пример:
/// ```zig
/// const valid = json.isValid("{\"a\":[1,true,null]}"); // true
/// const invalid = json.isValid("{bad}"); // false
/// ```
pub fn isValid(source: []const u8) bool {
    return parser_mod.isValid(source);
}

/// Строго валидирует синтаксис JSON согласно `options` (0 аллокаций).
/// При ошибке заполняет `options.diagnostics`, если он передан.
pub fn validate(source: []const u8, options: ParseOptions) ParseError!void {
    return parser_mod.validate(source, options);
}

/// Переформатирует JSON-строку согласно `options`.
/// При `options.sort_keys == false` работает потоково без построения DOM.
pub fn format(
    allocator: Allocator,
    source: []const u8,
    options: StringifyOptions,
) (ParseError || StringifyError)![]u8 {
    return formatWithParseOptions(allocator, source, .{}, options);
}

/// Переформатирует JSON-строку с отдельными настройками парсинга и сериализации.
pub fn formatWithParseOptions(
    allocator: Allocator,
    source: []const u8,
    parse_options: ParseOptions,
    stringify_options: StringifyOptions,
) (ParseError || StringifyError)![]u8 {
    if (stringify_options.sort_keys) {
        const doc = try parseValueWith(allocator, source, parse_options);
        defer doc.deinit();
        return stringifyWith(allocator, doc.root, stringify_options);
    }
    var parser = try Parser.init(source, parse_options);
    var aw: Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    parser.streamReformat(&aw.writer, stringify_options) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return aw.toOwnedSlice();
}

/// Минифицирует корректный JSON без построения DOM в памяти.
///
/// Возвращаемая строка принадлежит вызывающему коду и освобождается через `allocator.free(slice)`.
/// Возможные ошибки: `ParseError`, `StringifyError`.
///
/// Пример:
/// ```zig
/// const compact = try json.minify(allocator, "{\n  \"a\": 1,\n  \"b\": [2, 3]\n}");
/// defer allocator.free(compact);
/// // compact == "{\"a\":1,\"b\":[2,3]}"
/// ```
pub fn minify(allocator: Allocator, source: []const u8) (ParseError || StringifyError)![]u8 {
    return formatWithParseOptions(allocator, source, .{}, .{ .pretty = false });
}

/// Объединяет `overlay` поверх `base`, возвращая новый независимый `Document`.
///
/// Исходные `base` и `overlay` не изменяются. Внутренняя арена документа позволяет избежать
/// избыточных поэлементных освобождений при перезаписи ключей.
/// Для стандартного RFC 7396 JSON Merge Patch (где `null` удаляет ключи) используйте `mergePatch`.
///
/// Пример:
/// ```zig
/// const base = try json.parseValue(allocator, "{\"a\":1,\"b\":{\"x\":1}}");
/// defer base.deinit();
/// const overlay = try json.parseValue(allocator, "{\"b\":{\"y\":2},\"c\":3}");
/// defer overlay.deinit();
/// const merged = try json.merge(allocator, base.root, overlay.root, .{ .recursive = true });
/// defer merged.deinit();
/// // {"a":1,"b":{"x":1,"y":2},"c":3}
/// ```
pub fn merge(
    allocator: Allocator,
    base: Value,
    overlay: Value,
    options: MergeOptions,
) Allocator.Error!Document {
    return Value.mergeToDocument(allocator, base, overlay, options);
}

/// Применяет стандартный RFC 7396 JSON Merge Patch и возвращает новый `Document`.
/// Значение `null` в `patch_val` удаляет ключи из объектов; массивы заменяются целиком.
pub const mergePatch = pointer_mod.mergePatch;

/// Применяет RFC 6902 JSON Patch и возвращает новый `Document` (исходный `base` не меняется).
pub const applyPatch = pointer_mod.applyPatch;

/// Применяет RFC 6902 JSON Patch с подробной диагностикой `PatchDiagnostics`.
pub const applyPatchWith = pointer_mod.applyPatchWith;

/// Вычисляет RFC 6902 JSON Patch, преобразующий `old_val` в `new_val`.
pub const diff = pointer_mod.diff;

/// Экранирует один токен для RFC 6901 JSON Pointer (`~` -> `~0`, `/` -> `~1`).
pub const escapePointerToken = pointer_mod.escapePointerToken;

/// Создаёт глубокую независимую копию `value` в новом `Document`.
pub fn clone(allocator: Allocator, value: Value) Allocator.Error!Document {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const root = try value.clone(arena.allocator());
    return .{
        .arena = arena,
        .root = root,
    };
}

/// Проверяет глубокое структурное равенство двух значений `Value` (порядок ключей не важен, числа точны).
pub fn eql(a: Value, b: Value) bool {
    return a.eql(b);
}

// -----------------------------------------------------------------------------
// Файловые операции (Zig 0.17.1 std.Io)
// -----------------------------------------------------------------------------

pub const load = file_mod.load;
pub const loadWithOptions = file_mod.loadWithOptions;
pub const loadValue = file_mod.loadValue;
pub const loadValueWithOptions = file_mod.loadValueWithOptions;
pub const save = file_mod.save;
pub const savePretty = file_mod.savePretty;
pub const saveWithOptions = file_mod.saveWithOptions;
pub const loadOrDefault = file_mod.loadOrDefault;
pub const loadOrDefaultWithOptions = file_mod.loadOrDefaultWithOptions;
pub const loadOrCreate = file_mod.loadOrCreate;
pub const loadOrCreateWithOptions = file_mod.loadOrCreateWithOptions;
pub const getFile = file_mod.getFile;
pub const getFileWith = file_mod.getFileWith;
pub const setFile = file_mod.setFile;
pub const setFileWith = file_mod.setFileWith;
pub const removeFileValue = file_mod.removeFileValue;
pub const removeFileValueWith = file_mod.removeFileValueWith;

test {
    std.testing.refAllDecls(@This());
    _ = naming_mod;
    _ = options_mod;
    _ = diag_mod;
    _ = parser_mod;
    _ = path_mod;
    _ = pointer_mod;
    _ = value_mod;
    _ = serializer_mod;
    _ = reflection_mod;
    _ = file_mod;
    _ = stream_mod;
    _ = lines_mod;
}
