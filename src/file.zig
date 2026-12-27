//! Файловые операции для JSON на базе модели ввода-вывода Zig 0.17.1 (`std.Io`).
//!
//! Возможности:
//! - Атомарная потоковая запись через `createFileAtomic` + replace (исходный файл остаётся
//!   нетронутым при ошибке сериализации или записи).
//! - Настраиваемое ограничение размера входного файла (`max_file_size`).
//! - Безопасные `loadOrDefault` и `loadOrCreate`, реагирующие только на `error.FileNotFound`.
//! - Высокоуровневые `getFile`, `setFile`, `removeFileValue` с автоопределением стиля форматирования
//!   и сохранением порядка ключей и неизвестных полей.
//!
//! ВАЖНО О КОНКУРЕНТНОСТИ: атомарная замена файла защищает от повреждения данных при сбое,
//! но НЕ защищает от «потерянных обновлений» (lost updates) при одновременном цикле
//! чтение–изменение–запись из нескольких процессов. Для координации конкурентных писателей
//! используйте файловые блокировки или внешнюю синхронизацию.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const options_mod = @import("options.zig");
const diag_mod = @import("diagnostics.zig");
const parser_mod = @import("parser.zig");
const value_mod = @import("value.zig");
const serializer_mod = @import("serializer.zig");
const reflection_mod = @import("reflection.zig");

pub const LoadOptions = options_mod.LoadOptions;
pub const SaveOptions = options_mod.SaveOptions;
pub const FileModifyOptions = options_mod.FileModifyOptions;
pub const ExtractOptions = options_mod.ExtractOptions;
pub const ParseOptions = options_mod.ParseOptions;
pub const StringifyOptions = options_mod.StringifyOptions;
pub const ParseError = diag_mod.ParseError;
pub const ExtractError = diag_mod.ExtractError;
pub const StringifyError = diag_mod.StringifyError;
pub const MutateError = value_mod.MutateError;
pub const PathError = diag_mod.PathError;
pub const Parsed = reflection_mod.Parsed;
pub const Document = value_mod.Document;
pub const Value = value_mod.Value;

const file_write_buffer_size = 8192;

/// Набор ошибок при чтении и разборе JSON-файлов.
pub const LoadError = ParseError || Io.Dir.ReadFileAllocError;

/// Набор ошибок при сериализации и записи JSON-файлов.
pub const SaveError = StringifyError || Io.Dir.CreateFileAtomicError || Io.Dir.CreateDirPathError || Io.File.Atomic.ReplaceError || Io.File.OpenError || Io.File.SyncError || Io.Operation.FileWriteStreaming.Error || Io.Cancelable;

/// Набор ошибок для `getFile` / `getFileWith`.
pub const GetFileError = ExtractError || Io.Dir.ReadFileAllocError;

/// Набор ошибок для `setFile` / `setFileWith` / `removeFileValue` / `removeFileValueWith`.
pub const FileModifyError = LoadError || SaveError || MutateError;

/// Читает и десериализует JSON-файл в `Parsed(T)` с настройками по умолчанию.
pub fn load(
    comptime T: type,
    allocator: Allocator,
    io: Io,
    path: []const u8,
) LoadError!Parsed(T) {
    return loadWithOptions(T, allocator, io, path, .{});
}

/// Читает и десериализует JSON-файл в `Parsed(T)` с пользовательскими настройками `LoadOptions`.
/// Всегда принудительно копирует строки (`.copy_strings`), поэтому временный буфер файла освобождается сразу.
pub fn loadWithOptions(
    comptime T: type,
    allocator: Allocator,
    io: Io,
    path: []const u8,
    options: LoadOptions,
) LoadError!Parsed(T) {
    const dir = options.dir orelse Io.Dir.cwd();
    const bytes = try readFileChecked(allocator, io, path, dir, options.max_file_size, options.parse);
    defer allocator.free(bytes);

    var parse_opts = options.parse;
    parse_opts.allocation = .copy_strings;
    if (parse_opts.source_name == null) {
        parse_opts.source_name = path;
    }
    return reflection_mod.parseFromSlice(T, allocator, bytes, parse_opts);
}

/// Читает JSON-файл в динамический `Document` с настройками по умолчанию.
pub fn loadValue(
    allocator: Allocator,
    io: Io,
    path: []const u8,
) LoadError!Document {
    return loadValueWithOptions(allocator, io, path, .{});
}

/// Читает JSON-файл в динамический `Document` с пользовательскими настройками `LoadOptions`.
pub fn loadValueWithOptions(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    options: LoadOptions,
) LoadError!Document {
    const dir = options.dir orelse Io.Dir.cwd();
    const bytes = try readFileChecked(allocator, io, path, dir, options.max_file_size, options.parse);
    defer allocator.free(bytes);

    var parse_opts = options.parse;
    parse_opts.allocation = .copy_strings;
    if (parse_opts.source_name == null) {
        parse_opts.source_name = path;
    }
    var parser = try parser_mod.Parser.init(bytes, parse_opts);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const root = try Value.parseValue(&parser, arena.allocator());
    try parser.expectEnd();
    return .{
        .arena = arena,
        .root = root,
    };
}

fn readFileChecked(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    dir: Io.Dir,
    max_file_size: usize,
    parse_opts: ParseOptions,
) (ParseError || Io.Dir.ReadFileAllocError)![]u8 {
    return dir.readFileAlloc(io, path, allocator, .limited(max_file_size)) catch |err| switch (err) {
        error.StreamTooLong => {
            if (parse_opts.diagnostics) |d| {
                d.reset();
                d.error_kind = .max_size_exceeded;
                d.source_name = parse_opts.source_name orelse path;
                d.setMessage("File '{s}' exceeds max_file_size limit ({d} bytes).", .{ path, max_file_size });
            }
            return error.MaxSizeExceeded;
        },
        else => |e| return e,
    };
}

/// Атомарно сохраняет значение `value` как компактный JSON в файл `path`.
pub fn save(io: Io, path: []const u8, value: anytype) SaveError!void {
    return saveWithOptions(io, path, value, .{});
}

/// Атомарно сохраняет значение `value` как форматированный JSON (отступ 2 пробела) в файл `path`.
pub fn savePretty(io: Io, path: []const u8, value: anytype) SaveError!void {
    return saveWithOptions(io, path, value, .{
        .stringify = .{ .pretty = true },
    });
}

/// Записывает `value` напрямую в буферизованный файловый поток (8 КиБ) без создания полной строки в RAM.
/// При `options.atomic == true` (по умолчанию) сначала пишет во временный файл, и только после
/// успешной сериализации, сброса буфера и опционального `sync` атомарно заменяет цель.
pub fn saveWithOptions(
    io: Io,
    path: []const u8,
    value: anytype,
    options: SaveOptions,
) SaveError!void {
    return saveWithTrailingNewline(io, path, value, options, false);
}

fn saveWithTrailingNewline(
    io: Io,
    path: []const u8,
    value: anytype,
    options: SaveOptions,
    trailing_newline: bool,
) SaveError!void {
    const dir = options.dir orelse Io.Dir.cwd();
    var buffer: [file_write_buffer_size]u8 = undefined;

    if (options.atomic) {
        var atomic_file = try dir.createFileAtomic(io, path, .{
            .permissions = options.permissions,
            .make_path = options.make_path,
            .replace = true,
        });
        defer atomic_file.deinit(io);

        var file_writer = atomic_file.file.writer(io, &buffer);
        serializer_mod.writeValue(&file_writer.interface, value, options.stringify, options.allocator) catch |err| switch (err) {
            error.WriteFailed => return file_writer.err orelse error.WriteFailed,
            else => |e| return e,
        };
        if (trailing_newline) {
            file_writer.interface.writeByte('\n') catch |err| switch (err) {
                error.WriteFailed => return file_writer.err orelse error.WriteFailed,
            };
        }
        file_writer.interface.flush() catch |err| switch (err) {
            error.WriteFailed => return file_writer.err orelse error.WriteFailed,
        };
        if (options.sync) {
            try atomic_file.file.sync(io);
        }
        try atomic_file.replace(io);
        return;
    }

    if (options.make_path) {
        if (Io.Dir.path.dirname(path)) |dirname| {
            try dir.createDirPath(io, dirname);
        }
    }
    var file = try dir.createFile(io, path, .{
        .permissions = options.permissions,
        .truncate = true,
    });
    defer file.close(io);

    var file_writer = file.writer(io, &buffer);
    serializer_mod.writeValue(&file_writer.interface, value, options.stringify, options.allocator) catch |err| switch (err) {
        error.WriteFailed => return file_writer.err orelse error.WriteFailed,
        else => |e| return e,
    };
    if (trailing_newline) {
        file_writer.interface.writeByte('\n') catch |err| switch (err) {
            error.WriteFailed => return file_writer.err orelse error.WriteFailed,
        };
    }
    file_writer.interface.flush() catch |err| switch (err) {
        error.WriteFailed => return file_writer.err orelse error.WriteFailed,
    };
    if (options.sync) {
        try file.sync(io);
    }
}

/// Загружает `T` из `path`, возвращая глубокую копию `default_value` ТОЛЬКО при `error.FileNotFound`.
/// Повреждённый JSON и прочие ошибки ввода-вывода всегда пробрасываются.
pub fn loadOrDefault(
    comptime T: type,
    allocator: Allocator,
    io: Io,
    path: []const u8,
    default_value: T,
) LoadError!Parsed(T) {
    return loadOrDefaultWithOptions(T, allocator, io, path, default_value, .{});
}

/// Загружает `T` из `path` с настройками `LoadOptions`, подставляя `default_value` только если файл не найден.
pub fn loadOrDefaultWithOptions(
    comptime T: type,
    allocator: Allocator,
    io: Io,
    path: []const u8,
    default_value: T,
    options: LoadOptions,
) LoadError!Parsed(T) {
    return loadWithOptions(T, allocator, io, path, options) catch |err| switch (err) {
        error.FileNotFound => try wrapDefault(T, allocator, default_value),
        else => |e| return e,
    };
}

/// Загружает `T` из `path`. Если файл отсутствует (`error.FileNotFound`), атомарно создаёт его
/// с содержимым `default_value` и возвращает копию. Повреждённые файлы не перезаписываются.
pub fn loadOrCreate(
    comptime T: type,
    allocator: Allocator,
    io: Io,
    path: []const u8,
    default_value: T,
) (LoadError || SaveError)!Parsed(T) {
    return loadOrCreateWithOptions(T, allocator, io, path, default_value, .{}, .{ .stringify = .{ .pretty = true } });
}

/// Вариант `loadOrCreate` с явными `LoadOptions` и `SaveOptions`.
pub fn loadOrCreateWithOptions(
    comptime T: type,
    allocator: Allocator,
    io: Io,
    path: []const u8,
    default_value: T,
    load_options: LoadOptions,
    save_options: SaveOptions,
) (LoadError || SaveError)!Parsed(T) {
    return loadWithOptions(T, allocator, io, path, load_options) catch |err| switch (err) {
        error.FileNotFound => {
            try saveWithOptions(io, path, default_value, save_options);
            return try wrapDefault(T, allocator, default_value);
        },
        else => |e| return e,
    };
}

// -----------------------------------------------------------------------------
// Точечное чтение, изменение и удаление значений в JSON-файле по пути
// -----------------------------------------------------------------------------

/// Извлекает одно значение типа `T` по пути `json_path` из файла `file_path` без построения полного DOM.
///
/// Пример:
/// ```zig
/// const port = try json.getFile(u16, gpa, io, "config.json", "server.port");
/// defer port.deinit();
/// ```
pub fn getFile(
    comptime T: type,
    allocator: Allocator,
    io: Io,
    file_path: []const u8,
    json_path: []const u8,
) GetFileError!Parsed(T) {
    return getFileWith(T, allocator, io, file_path, json_path, .{});
}

/// Вариант `getFile` с пользовательскими настройками `LoadOptions`.
pub fn getFileWith(
    comptime T: type,
    allocator: Allocator,
    io: Io,
    file_path: []const u8,
    json_path: []const u8,
    options: LoadOptions,
) GetFileError!Parsed(T) {
    const dir = options.dir orelse Io.Dir.cwd();
    const bytes = try readFileChecked(allocator, io, file_path, dir, options.max_file_size, options.parse);
    defer allocator.free(bytes);

    var parse_opts = options.parse;
    parse_opts.allocation = .copy_strings;
    if (parse_opts.source_name == null) {
        parse_opts.source_name = file_path;
    }
    return reflection_mod.extractFromSlice(T, allocator, bytes, json_path, .{
        .parse = parse_opts,
        .validate_full = true,
    });
}

/// Автоматически определяет стиль форматирования JSON по исходному тексту
/// (compact/pretty, пробелы или табы, ширину отступа и завершающий перевод строки).
const DetectedStyle = struct {
    stringify: StringifyOptions,
    trailing_newline: bool,
};

fn detectFormatting(bytes: []const u8) DetectedStyle {
    var style: DetectedStyle = .{
        .stringify = .{ .pretty = false },
        .trailing_newline = bytes.len > 0 and bytes[bytes.len - 1] == '\n',
    };

    var in_string = false;
    var escaped = false;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        if (c == '"') {
            in_string = true;
            continue;
        }
        if (c == '\n') {
            var j = i + 1;
            if (j < bytes.len and (bytes[j] == ' ' or bytes[j] == '\t')) {
                const indent_char = bytes[j];
                var count: usize = 0;
                while (j < bytes.len and bytes[j] == indent_char) : (j += 1) {
                    count += 1;
                }
                if (j < bytes.len and bytes[j] != '\n' and bytes[j] != '\r') {
                    style.stringify.pretty = true;
                    style.stringify.indent_char = indent_char;
                    style.stringify.indent_size = @intCast(@min(count, 16));
                    break;
                }
            }
        }
    }
    return style;
}

/// Обновляет одно значение по пути `json_path` в файле `file_path`, сохраняя остальные ключи,
/// их порядок и стиль форматирования. Запись выполняется атомарно.
///
/// Повреждённые JSON-файлы никогда не перезаписываются.
/// Атомарная замена не защищает от потерянных обновлений при конкурентной записи из нескольких процессов.
pub fn setFile(
    allocator: Allocator,
    io: Io,
    file_path: []const u8,
    json_path: []const u8,
    value: anytype,
) FileModifyError!void {
    return setFileWith(allocator, io, file_path, json_path, value, .{});
}

/// Вариант `setFile` с пользовательскими настройками `FileModifyOptions`.
pub fn setFileWith(
    allocator: Allocator,
    io: Io,
    file_path: []const u8,
    json_path: []const u8,
    value: anytype,
    options: FileModifyOptions,
) FileModifyError!void {
    const dir = options.dir orelse Io.Dir.cwd();
    const maybe_bytes: ?[]u8 = readFileChecked(allocator, io, file_path, dir, options.max_file_size, options.parse) catch |err| switch (err) {
        error.FileNotFound => if (options.create_if_missing) null else return err,
        else => |e| return e,
    };
    defer if (maybe_bytes) |b| allocator.free(b);

    const detected: DetectedStyle = if (maybe_bytes) |b|
        detectFormatting(b)
    else
        .{ .stringify = .{ .pretty = true }, .trailing_newline = true };

    var doc = if (maybe_bytes) |b| blk: {
        var parse_opts = options.parse;
        parse_opts.allocation = .copy_strings;
        if (parse_opts.source_name == null) {
            parse_opts.source_name = file_path;
        }
        var parser = try parser_mod.Parser.init(b, parse_opts);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const root = try Value.parseValue(&parser, arena.allocator());
        try parser.expectEnd();
        break :blk Document{
            .arena = arena,
            .root = root,
        };
    } else Document.initObject(allocator);
    defer doc.deinit();

    try doc.setPath(json_path, value);

    const str_opts = options.stringify orelse detected.stringify;
    const trailing_nl = if (options.stringify != null) false else detected.trailing_newline;
    try saveWithTrailingNewline(io, file_path, doc.root, .{
        .dir = options.dir,
        .atomic = options.atomic,
        .make_path = options.make_path,
        .sync = options.sync,
        .permissions = options.permissions,
        .stringify = str_opts,
        .allocator = allocator,
    }, trailing_nl);
}

/// Удаляет значение по пути `json_path` из файла `file_path`.
///
/// Возвращает `true`, если значение существовало и файл был атомарно обновлён;
/// `false`, если путь отсутствовал (файл при этом не перезаписывается).
/// Повреждённые JSON-файлы никогда не перезаписываются.
pub fn removeFileValue(
    allocator: Allocator,
    io: Io,
    file_path: []const u8,
    json_path: []const u8,
) FileModifyError!bool {
    return removeFileValueWith(allocator, io, file_path, json_path, .{});
}

/// Вариант `removeFileValue` с пользовательскими настройками `FileModifyOptions`.
pub fn removeFileValueWith(
    allocator: Allocator,
    io: Io,
    file_path: []const u8,
    json_path: []const u8,
    options: FileModifyOptions,
) FileModifyError!bool {
    const dir = options.dir orelse Io.Dir.cwd();
    const bytes = try readFileChecked(allocator, io, file_path, dir, options.max_file_size, options.parse);
    defer allocator.free(bytes);

    const detected = detectFormatting(bytes);
    var parse_opts = options.parse;
    parse_opts.allocation = .copy_strings;
    if (parse_opts.source_name == null) {
        parse_opts.source_name = file_path;
    }
    var doc = blk: {
        var parser = try parser_mod.Parser.init(bytes, parse_opts);
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const root = try Value.parseValue(&parser, arena.allocator());
        try parser.expectEnd();
        break :blk Document{
            .arena = arena,
            .root = root,
        };
    };
    defer doc.deinit();

    const removed = try doc.removePath(json_path);
    if (!removed) return false;

    const str_opts = options.stringify orelse detected.stringify;
    const trailing_nl = if (options.stringify != null) false else detected.trailing_newline;
    try saveWithTrailingNewline(io, file_path, doc.root, .{
        .dir = options.dir,
        .atomic = options.atomic,
        .make_path = options.make_path,
        .sync = options.sync,
        .permissions = options.permissions,
        .stringify = str_opts,
        .allocator = allocator,
    }, trailing_nl);
    return true;
}

fn wrapDefault(comptime T: type, allocator: Allocator, default_value: T) Allocator.Error!Parsed(T) {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const cloned = try reflection_mod.cloneTypedIntoArena(T, arena.allocator(), default_value);
    return .{
        .arena = arena,
        .value = cloned,
    };
}
