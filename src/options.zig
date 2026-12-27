//! Структуры настроек для парсинга, сериализации, извлечения, потоковой обработки,
//! JSON Lines и файловых операций.
//!
//! Значения по умолчанию строго соответствуют RFC 8259 и безопасной модели владения памятью.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Diagnostics = @import("diagnostics.zig").Diagnostics;
pub const NamingStrategy = @import("naming.zig").NamingStrategy;

/// Политика обработки дублирующихся ключей в JSON-объекте.
pub const DuplicateKeyBehavior = enum {
    /// Строгий режим (по умолчанию): вернуть `error.DuplicateKey`.
    @"error",
    /// Сохранить первое значение; для типизированного парсинга последующие дубликаты всё равно валидируются.
    use_first,
    /// Перезаписывать предыдущие значения последним встреченным.
    use_last,
};

/// Стратегия выделения памяти для строковых значений при парсинге.
pub const AllocationStrategy = enum {
    /// Безопасный режим (по умолчанию): копировать строки в арену результата.
    /// Исходный JSON-буфер можно освободить сразу после парсинга.
    copy_strings,
    /// Режим zero-copy: заимствовать срезы напрямую из входной строки, если не требуется деэкранирование.
    /// Вызывающий код ОБЯЗАН сохранять исходный буфер живым и неизменным до вызова `deinit()`.
    borrow_strings,
};

/// Формат сериализации значений Zig `enum`.
pub const EnumFormat = enum {
    /// Сериализовать имена тегов как JSON-строки (по умолчанию).
    string,
    /// Сериализовать целочисленное представление (`@backingInt`) как JSON-число.
    integer,
};

/// Стратегия объединения двух JSON-массивов в функции `merge`.
pub const ArrayMergeStrategy = enum {
    /// Заменить целевой массив глубокой копией массива из патча.
    replace,
    /// Дописать глубокие копии элементов массива из патча в конец целевого массива.
    append,
};

/// Поведение итератора JSON Lines при встрече пустой (или состоящей только из пробелов) строки.
pub const EmptyLineBehavior = enum {
    /// Пропускать пустые строки (по умолчанию).
    skip,
    /// Возвращать синтаксическую ошибку `error.SyntaxError`.
    @"error",
};

/// Поведение итератора JSON Lines при встрече повреждённой записи.
pub const InvalidLineBehavior = enum {
    /// Остановиться и вернуть ошибку с номером строки (по умолчанию).
    @"error",
    /// Пропустить повреждённую строку и увеличить счётчик `skipped_lines`.
    skip,
};

/// Настройки парсинга и валидации JSON.
/// По умолчанию соблюдается строгий стандарт RFC 8259 и безопасное копирование строк.
pub const ParseOptions = struct {
    /// Если `false`, неизвестное поле при разборе структуры возвращает `error.UnknownField`.
    ignore_unknown_fields: bool = false,
    /// Максимально допустимая глубина вложенности объектов и массивов.
    max_depth: u32 = 128,
    /// Максимально допустимый размер входных данных в байтах (`null` — без ограничения).
    max_size: ?usize = 64 * 1024 * 1024,
    /// Политика обработки повторяющихся ключей в JSON-объекте.
    duplicate_keys: DuplicateKeyBehavior = .@"error",
    /// Разрешить комментарии `// ...` и `/* ... */` (нестандартное расширение).
    allow_comments: bool = false,
    /// Разрешить одну завершающую запятую перед `]` или `}` (нестандартное расширение).
    allow_trailing_commas: bool = false,
    /// Стратегия владения строками. По умолчанию `.copy_strings`.
    allocation: AllocationStrategy = .copy_strings,
    /// Для динамического `Value`: если `true`, числа разбираются в `integer`/`float`
    /// (с сохранением точного `number_string` при выходе за пределы); если `false` — все числа остаются `number_string`.
    parse_numbers: bool = true,
    /// Автоматическое преобразование имён полей структур. Не влияет на словари и явные `json_fields.rename`.
    naming: NamingStrategy = .original,
    /// Необязательный приёмник подробной диагностики (заполняется только при ошибке, без heap-аллокаций).
    diagnostics: ?*Diagnostics = null,
    /// Необязательное имя источника (например, `"config.json"`), отображаемое в диагностике.
    source_name: ?[]const u8 = null,
};

/// Настройки сериализации JSON.
pub const StringifyOptions = struct {
    /// Форматированный вывод с переносами строк и отступами.
    pretty: bool = false,
    /// Количество символов `indent_char` на один уровень вложенности при `pretty = true`.
    indent_size: u8 = 2,
    /// Символ отступа при `pretty = true` (обычно `' '` или `'\t'`).
    indent_char: u8 = ' ',
    /// Сортировать ключи объектов лексикографически (по байтам).
    /// Для структур сортировка выполняется на этапе компиляции.
    sort_keys: bool = false,
    /// Пропускать optional-поля структур со значением `null`.
    skip_null: bool = false,
    /// Пропускать поля структур, равные их значению по умолчанию.
    skip_default: bool = false,
    /// Экранировать все не-ASCII символы Unicode в `\uXXXX` (или суррогатные пары).
    escape_unicode: bool = false,
    /// Формат сериализации `enum`.
    enum_format: EnumFormat = .string,
    /// Автоматическое преобразование имён полей структур. Не влияет на словари и явные `json_fields.rename`.
    naming: NamingStrategy = .original,
    /// Если `true`, кодировать срезы/массивы `u8` как JSON-массивы чисел, а не строки.
    emit_strings_as_arrays: bool = false,
};

/// Настройки извлечения значения по пути (`extractWith`, `extractScalarWith`).
pub const ExtractOptions = struct {
    /// Базовые настройки парсинга и диагностики.
    parse: ParseOptions = .{},
    /// Если `true` (по умолчанию), валидируется весь JSON-документ до конца, даже если целевое значение найдено рано.
    /// При `false` парсинг останавливается сразу после извлечения целевого значения (быстрее, но хвост документа не проверяется).
    validate_full: bool = true,
};

/// Настройки чтения JSON из файлов.
pub const LoadOptions = struct {
    /// Каталог, относительно которого разрешаются относительные пути (`null` — `std.Io.Dir.cwd()`).
    dir: ?std.Io.Dir = null,
    /// Максимально допустимый размер файла в байтах (при превышении возвращается `error.MaxSizeExceeded`).
    max_file_size: usize = 64 * 1024 * 1024,
    /// Настройки парсинга. Поле `allocation` для файловых функций всегда принудительно равно `.copy_strings`.
    parse: ParseOptions = .{},
};

/// Настройки записи JSON в файлы.
pub const SaveOptions = struct {
    /// Каталог, относительно которого разрешаются относительные пути (`null` — `std.Io.Dir.cwd()`).
    dir: ?std.Io.Dir = null,
    /// Писать во временный файл с атомарной заменой цели при успехе.
    /// Гарантирует сохранность исходного файла при любой ошибке сериализации или записи.
    atomic: bool = true,
    /// Автоматически создавать отсутствующие родительские каталоги.
    make_path: bool = false,
    /// Выполнить `file.sync(io)` перед заменой целевого файла.
    sync: bool = false,
    /// Права доступа для создаваемого файла.
    permissions: std.Io.File.Permissions = .default_file,
    /// Настройки сериализации.
    stringify: StringifyOptions = .{},
    /// Необязательный аллокатор для временной сортировки больших динамических объектов (`sort_keys = true`).
    allocator: ?Allocator = null,
};

/// Настройки точечного изменения и удаления значений в JSON-файлах (`setFileWith`, `removeFileValueWith`).
pub const FileModifyOptions = struct {
    /// Каталог, относительно которого разрешаются относительные пути (`null` — `std.Io.Dir.cwd()`).
    dir: ?std.Io.Dir = null,
    /// Максимальный размер читаемого файла в байтах.
    max_file_size: usize = 64 * 1024 * 1024,
    /// Настройки парсинга исходного файла.
    parse: ParseOptions = .{},
    /// Явные настройки сериализации. Если `null`, стиль форматирования (отступы, minify, завершающий `\n`)
    /// определяется автоматически по исходному файлу.
    stringify: ?StringifyOptions = null,
    /// Записывать через временный файл и атомарную замену.
    atomic: bool = true,
    /// Автоматически создавать родительские каталоги при записи.
    make_path: bool = false,
    /// Выполнить `file.sync(io)` перед заменой.
    sync: bool = false,
    /// Права доступа для нового файла.
    permissions: std.Io.File.Permissions = .default_file,
    /// В `setFileWith`: создать новый JSON-объект, если файл отсутствует (`error.FileNotFound`).
    /// Повреждённые файлы никогда не перезаписываются.
    create_if_missing: bool = false,
};

/// Настройки потокового парсинга и итератора больших массивов (`iterateWith`, `parseFromReader`, `parseValueFromReader`).
pub const StreamOptions = struct {
    /// Настройки парсинга (`max_size` ограничивает общий объём прочитанных байт из потока).
    parse: ParseOptions = .{},
    /// Размер внутреннего кольцевого буфера чтения в байтах (минимум 1).
    buffer_size: usize = 8192,
    /// Максимально допустимый размер одного строкового/числового токена в байтах.
    max_token_bytes: usize = 16 * 1024 * 1024,
};

/// Настройки итератора JSON Lines / NDJSON (`linesWith`).
pub const LinesOptions = struct {
    /// Настройки парсинга каждой записи.
    parse: ParseOptions = .{},
    /// Максимально допустимая длина одной строки в байтах (без символа перевода строки).
    max_line_len: usize = 16 * 1024 * 1024,
    /// Максимальный суммарный объём данных, прочитанных из потока (`null` — без ограничения).
    max_total_bytes: ?usize = null,
    /// Реакция на пустые или пробельные строки.
    empty_lines: EmptyLineBehavior = .skip,
    /// Реакция на повреждённые JSON-строки.
    on_invalid_line: InvalidLineBehavior = .@"error",
    /// Размер внутреннего буфера чтения из потока в байтах.
    buffer_size: usize = 8192,
};

/// Настройки добавления одной записи в JSON Lines файл (`appendLineWith`).
pub const AppendLineOptions = struct {
    /// Каталог, относительно которого разрешаются относительные пути (`null` — `std.Io.Dir.cwd()`).
    dir: ?std.Io.Dir = null,
    /// Настройки сериализации. Поле `pretty` принудительно сбрасывается в `false`, чтобы гарантировать одну строку.
    stringify: StringifyOptions = .{},
    /// Создавать отсутствующие родительские каталоги.
    make_path: bool = false,
    /// Выполнить `file.sync(io)` после записи.
    sync: bool = false,
    /// Права доступа при создании нового файла.
    permissions: std.Io.File.Permissions = .default_file,
    /// Необязательный аллокатор для `sort_keys` на больших динамических объектах.
    allocator: ?Allocator = null,
};

/// Настройки объединения двух JSON-значений (`merge`).
///
/// Для стандартного RFC 7396 JSON Merge Patch используйте функции `mergePatch` / `Document.mergePatch`.
pub const MergeOptions = struct {
    /// Рекурсивно объединять вложенные объекты, если обе стороны являются объектами.
    recursive: bool = true,
    /// Стратегия объединения массивов.
    arrays: ArrayMergeStrategy = .replace,
};
