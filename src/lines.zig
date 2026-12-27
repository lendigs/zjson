//! Поддержка формата JSON Lines / NDJSON (один компактный JSON-объект на строку).
//!
//! Обеспечивает потоковое чтение с ограниченным потреблением памяти (не зависит от длины файла;
//! определяется `buffer_size` и размером крупнейшей строки/записи, до `max_line_len`),
//! обработку LF и CRLF, последней строки без перевода строки, явную политику
//! пустых и повреждённых строк, а также безопасное дописывание одной записи в файл
//! без загрузки всего файла в память.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const options_mod = @import("options.zig");
const diag_mod = @import("diagnostics.zig");
const parser_mod = @import("parser.zig");
const serializer_mod = @import("serializer.zig");
const reflection_mod = @import("reflection.zig");
const value_mod = @import("value.zig");
const stream_mod = @import("stream.zig");

pub const LinesOptions = options_mod.LinesOptions;
pub const AppendLineOptions = options_mod.AppendLineOptions;
pub const StringifyOptions = options_mod.StringifyOptions;
pub const ParseError = diag_mod.ParseError;
pub const StringifyError = diag_mod.StringifyError;
pub const Parsed = reflection_mod.Parsed;
pub const Value = value_mod.Value;

/// Ошибки чтения записей JSON Lines.
pub const LinesError = ParseError || Io.Reader.Error;

/// Ошибки добавления записи JSON Lines в файл.
pub const AppendLineError = StringifyError || Io.Dir.CreateDirPathError || Io.File.OpenError || Io.File.LengthError || Io.File.ReadPositionalError || Io.File.SeekError || Io.File.SyncError || Io.Operation.FileWriteStreaming.Error || Io.Cancelable;

/// Потоковый итератор записей JSON Lines / NDJSON.
///
/// Поддерживает десериализацию в пользовательские структуры и динамический `Value`.
/// Рабочий буфер строки и арена текущего элемента переиспользуются (память пропорциональна
/// `buffer_size` и размеру крупнейшей строки/записи, до `max_line_len`).
///
/// Пример:
/// ```zig
/// var it = try json.lines(Metric, allocator, &reader);
/// defer it.deinit();
///
/// while (try it.next()) |m| {
///     std.debug.print("cpu={d}\n", .{m.cpu});
/// }
/// ```
pub fn LinesIterator(comptime T: type) type {
    return struct {
        const Self = @This();

        reader: *Io.Reader,
        backing_allocator: Allocator,
        options: LinesOptions,
        io_buf: []u8,
        io_pos: usize = 0,
        io_end: usize = 0,
        eof: bool = false,
        total_bytes: usize = 0,

        line_buf: std.ArrayList(u8) = .empty,
        item_arena: std.heap.ArenaAllocator,
        /// Номер последней прочитанной строки (с 1).
        line_number: usize = 0,
        /// Количество пропущенных повреждённых строк при `on_invalid_line = .skip`.
        skipped_lines: usize = 0,

        /// Создаёт итератор JSON Lines поверх `reader`.
        pub fn init(
            backing_allocator: Allocator,
            reader: *Io.Reader,
            options: LinesOptions,
        ) Allocator.Error!Self {
            const buf_size = @max(@as(usize, 1), options.buffer_size);
            const io_buf = try backing_allocator.alloc(u8, buf_size);
            return .{
                .reader = reader,
                .backing_allocator = backing_allocator,
                .options = options,
                .io_buf = io_buf,
                .item_arena = std.heap.ArenaAllocator.init(backing_allocator),
            };
        }

        /// Освобождает буферы чтения, строки и арену текущего элемента.
        pub fn deinit(self: *Self) void {
            self.item_arena.deinit();
            self.line_buf.deinit(self.backing_allocator);
            self.backing_allocator.free(self.io_buf);
            self.* = undefined;
        }

        /// Читает следующую строку (с поддержкой LF, CRLF и последней строки без `\n`) в `self.line_buf`.
        fn readNextLine(self: *Self) LinesError!?[]const u8 {
            self.line_buf.clearRetainingCapacity();
            var saw_any = false;

            while (true) {
                if (self.io_pos >= self.io_end) {
                    if (self.eof) {
                        if (!saw_any) return null;
                        break;
                    }
                    self.io_pos = 0;
                    self.io_end = 0;
                    const n = try stream_mod.readAvailable(self.reader, self.io_buf);
                    if (n == 0) {
                        self.eof = true;
                        if (!saw_any) return null;
                        break;
                    }
                    self.io_end = n;
                }

                const slice = self.io_buf[self.io_pos..self.io_end];
                if (std.mem.indexOfScalar(u8, slice, '\n')) |nl_idx| {
                    const chunk = slice[0..nl_idx];
                    try self.checkLimits(chunk.len, chunk.len + 1);
                    try self.line_buf.appendSlice(self.backing_allocator, chunk);
                    self.io_pos += nl_idx + 1;
                    self.total_bytes += nl_idx + 1;
                    saw_any = true;
                    break;
                }

                try self.checkLimits(slice.len, slice.len);
                try self.line_buf.appendSlice(self.backing_allocator, slice);
                self.total_bytes += slice.len;
                self.io_pos = self.io_end;
                saw_any = true;
            }

            self.line_number += 1;
            var line = self.line_buf.items;
            // Убираем завершающий '\r' для CRLF.
            if (line.len > 0 and line[line.len - 1] == '\r') {
                line = line[0 .. line.len - 1];
            }
            return line;
        }

        fn checkLimits(self: *Self, extra_line: usize, extra_total: usize) ParseError!void {
            if (self.line_buf.items.len +| extra_line > self.options.max_line_len) {
                if (self.options.parse.diagnostics) |d| {
                    d.reset();
                    d.error_kind = .max_size_exceeded;
                    d.line = self.line_number + 1;
                    d.source_name = self.options.parse.source_name;
                    d.setMessage("Line exceeds max_line_len ({d} bytes).", .{self.options.max_line_len});
                }
                return error.MaxSizeExceeded;
            }
            if (self.options.max_total_bytes) |limit| {
                if (self.total_bytes +| extra_total > limit) {
                    if (self.options.parse.diagnostics) |d| {
                        d.reset();
                        d.error_kind = .max_size_exceeded;
                        d.line = self.line_number + 1;
                        d.source_name = self.options.parse.source_name;
                        d.setMessage("Stream exceeds max_total_bytes ({d} bytes).", .{limit});
                    }
                    return error.MaxSizeExceeded;
                }
            }
        }

        fn isWhitespaceOnly(line: []const u8) bool {
            for (line) |c| {
                if (c != ' ' and c != '\t' and c != '\r') return false;
            }
            return true;
        }

        fn parseLineInto(self: *Self, line: []const u8, target_allocator: Allocator) ParseError!T {
            var opts = self.options.parse;
            opts.allocation = .copy_strings; // line_buf переиспользуется на следующем шаге.
            var parser = try parser_mod.Parser.init(line, opts);
            const value = if (T == Value)
                try Value.parseValue(&parser, target_allocator)
            else
                try reflection_mod.parseTyped(T, &parser, target_allocator);
            try parser.expectEnd();
            return value;
        }

        /// Возвращает следующую запись JSON Lines либо `null` в конце потока.
        ///
        /// Возвращённое значение действительно до следующего вызова `next()` или `deinit()`.
        /// Для независимого владения используйте `nextOwned(allocator)` или `detach(allocator, elem)`.
        pub fn next(self: *Self) LinesError!?T {
            _ = self.item_arena.reset(.retain_capacity);

            while (true) {
                const line = try self.readNextLine() orelse return null;
                if (isWhitespaceOnly(line)) {
                    switch (self.options.empty_lines) {
                        .skip => continue,
                        .@"error" => {
                            if (self.options.parse.diagnostics) |d| {
                                d.reset();
                                d.error_kind = .syntax_error;
                                d.line = self.line_number;
                                d.column = 1;
                                d.source_name = self.options.parse.source_name;
                                d.setMessage("Empty line is not allowed.", .{});
                            }
                            return error.SyntaxError;
                        },
                    }
                }

                const val = self.parseLineInto(line, self.item_arena.allocator()) catch |err| {
                    if (self.options.parse.diagnostics) |d| {
                        d.line = self.line_number;
                    }
                    if (self.options.on_invalid_line == .skip and err != error.OutOfMemory) {
                        self.skipped_lines += 1;
                        _ = self.item_arena.reset(.retain_capacity);
                        continue;
                    }
                    return err;
                };
                return val;
            }
        }

        /// Возвращает следующую запись в независимом `Parsed(T)`.
        pub fn nextOwned(self: *Self, allocator: Allocator) LinesError!?Parsed(T) {
            while (true) {
                const line = try self.readNextLine() orelse return null;
                if (isWhitespaceOnly(line)) {
                    switch (self.options.empty_lines) {
                        .skip => continue,
                        .@"error" => {
                            if (self.options.parse.diagnostics) |d| {
                                d.reset();
                                d.error_kind = .syntax_error;
                                d.line = self.line_number;
                                d.column = 1;
                                d.source_name = self.options.parse.source_name;
                                d.setMessage("Empty line is not allowed.", .{});
                            }
                            return error.SyntaxError;
                        },
                    }
                }

                var arena = std.heap.ArenaAllocator.init(allocator);
                errdefer arena.deinit();
                const val = self.parseLineInto(line, arena.allocator()) catch |err| {
                    if (self.options.parse.diagnostics) |d| {
                        d.line = self.line_number;
                    }
                    if (self.options.on_invalid_line == .skip and err != error.OutOfMemory) {
                        arena.deinit();
                        self.skipped_lines += 1;
                        continue;
                    }
                    return err;
                };
                return .{
                    .arena = arena,
                    .value = val,
                };
            }
        }

        /// Клонирует запись из `next()` в независимый `Parsed(T)`.
        pub fn detach(_: *const Self, allocator: Allocator, elem: T) Allocator.Error!Parsed(T) {
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            const cloned = try reflection_mod.cloneTypedIntoArena(T, arena.allocator(), elem);
            return .{
                .arena = arena,
                .value = cloned,
            };
        }
    };
}

/// Записывает одно значение в компактном однострочном формате JSON с завершающим `'\n'`.
///
/// Принудительно отключает `pretty`, чтобы не допустить появления многострочного JSON в потоке NDJSON.
pub fn writeLine(writer: *Io.Writer, value: anytype) StringifyError!void {
    return writeLineWith(writer, value, .{}, null);
}

/// Записывает одну строку JSON Lines с пользовательскими настройками (`pretty` всегда принудительно `false`).
pub fn writeLineWith(
    writer: *Io.Writer,
    value: anytype,
    options: StringifyOptions,
    allocator: ?Allocator,
) StringifyError!void {
    var opts = options;
    opts.pretty = false;
    try serializer_mod.writeValue(writer, value, opts, allocator);
    try writer.writeByte('\n');
}

/// Дописывает одну компактную JSON-запись в конец файла JSON Lines без загрузки файла в память.
///
/// Если существующий непустой файл не заканчивается на `'\n'`, перед новой записью автоматически
/// добавляется перевод строки.
pub fn appendLine(io: Io, path: []const u8, value: anytype) AppendLineError!void {
    return appendLineWith(io, path, value, .{});
}

/// Дописывает одну запись в файл JSON Lines с пользовательскими настройками `AppendLineOptions`.
///
/// ПРИМЕЧАНИЕ: одновременная запись в один и тот же файл из нескольких процессов требует
/// внешней координации/блокировки на уровне ОС.
pub fn appendLineWith(
    io: Io,
    path: []const u8,
    value: anytype,
    options: AppendLineOptions,
) AppendLineError!void {
    const dir = options.dir orelse Io.Dir.cwd();
    if (options.make_path) {
        if (Io.Dir.path.dirname(path)) |dirname| {
            try dir.createDirPath(io, dirname);
        }
    }

    var file = try dir.createFile(io, path, .{
        .read = true,
        .truncate = false,
        .permissions = options.permissions,
    });
    defer file.close(io);

    const file_len = try file.length(io);
    var needs_leading_newline = false;
    if (file_len > 0) {
        var last_byte: [1]u8 = undefined;
        const n = try file.readPositional(io, &.{&last_byte}, file_len - 1);
        if (n == 1 and last_byte[0] != '\n') {
            needs_leading_newline = true;
        }
    }

    var buf: [4096]u8 = undefined;
    var fw = file.writer(io, &buf);
    fw.seekTo(file_len) catch |err| switch (err) {
        error.WriteFailed => return fw.err orelse error.WriteFailed,
        else => |e| return e,
    };

    var str_opts = options.stringify;
    str_opts.pretty = false;

    if (needs_leading_newline) {
        fw.interface.writeByte('\n') catch |err| switch (err) {
            error.WriteFailed => return fw.err orelse error.WriteFailed,
        };
    }

    serializer_mod.writeValue(&fw.interface, value, str_opts, options.allocator) catch |err| switch (err) {
        error.WriteFailed => return fw.err orelse error.WriteFailed,
        else => |e| return e,
    };
    fw.interface.writeByte('\n') catch |err| switch (err) {
        error.WriteFailed => return fw.err orelse error.WriteFailed,
    };
    fw.interface.flush() catch |err| switch (err) {
        error.WriteFailed => return fw.err orelse error.WriteFailed,
    };
    if (options.sync) {
        try file.sync(io);
    }
}
