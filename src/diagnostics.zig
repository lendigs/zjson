//! Наборы ошибок и структурированная диагностика без выделения памяти в куче.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Ошибки парсинга, валидации и десериализации JSON.
pub const ParseError = error{
    SyntaxError,
    UnexpectedEof,
    UnexpectedToken,
    TrailingData,
    InvalidUtf8,
    InvalidEscape,
    InvalidSurrogate,
    InvalidNumber,
    TypeMismatch,
    Overflow,
    MissingField,
    UnknownField,
    DuplicateKey,
    InvalidEnumTag,
    LengthMismatch,
    MaxDepthExceeded,
    MaxSizeExceeded,
    OutOfMemory,
};

/// Ошибки сериализации JSON.
pub const StringifyError = std.Io.Writer.Error || error{
    InvalidFloat,
    InvalidUtf8,
    OutOfMemory,
};

/// Ошибки разбора и навигации по синтаксису путей (`server.host`, `users[0].name`).
pub const PathError = error{
    InvalidPath,
    KeyNotFound,
    IndexOutOfBounds,
    NotAnObject,
    NotAnArray,
};

/// Ошибки разбора и применения RFC 6901 JSON Pointer (`/server/host`, `/users/0`).
pub const PointerError = error{
    InvalidPointer,
    KeyNotFound,
    IndexOutOfBounds,
    NotAnObject,
    NotAnArray,
};

/// Ошибки применения RFC 6902 JSON Patch.
pub const PatchError = PointerError || error{
    InvalidPatch,
    InvalidOperation,
    MissingField,
    TypeMismatch,
    TestFailed,
    MoveIntoDescendant,
    OutOfMemory,
};

/// Набор ошибок для функций извлечения (`extract`, `extractWith`, `extractScalar`).
pub const ExtractError = ParseError || PathError;

/// Классификация ошибки парсинга внутри структуры `Diagnostics`.
pub const ErrorKind = enum {
    none,
    syntax_error,
    unexpected_eof,
    unexpected_token,
    trailing_data,
    invalid_utf8,
    invalid_escape,
    invalid_surrogate,
    invalid_number,
    type_mismatch,
    overflow,
    missing_field,
    unknown_field,
    duplicate_key,
    invalid_enum_tag,
    length_mismatch,
    max_depth_exceeded,
    max_size_exceeded,
    out_of_memory,

    /// Возвращает имя ошибки в PascalCase, совпадающее с тегом `ParseError`.
    pub fn name(self: ErrorKind) []const u8 {
        return switch (self) {
            .none => "None",
            .syntax_error => "SyntaxError",
            .unexpected_eof => "UnexpectedEof",
            .unexpected_token => "UnexpectedToken",
            .trailing_data => "TrailingData",
            .invalid_utf8 => "InvalidUtf8",
            .invalid_escape => "InvalidEscape",
            .invalid_surrogate => "InvalidSurrogate",
            .invalid_number => "InvalidNumber",
            .type_mismatch => "TypeMismatch",
            .overflow => "Overflow",
            .missing_field => "MissingField",
            .unknown_field => "UnknownField",
            .duplicate_key => "DuplicateKey",
            .invalid_enum_tag => "InvalidEnumTag",
            .length_mismatch => "LengthMismatch",
            .max_depth_exceeded => "MaxDepthExceeded",
            .max_size_exceeded => "MaxSizeExceeded",
            .out_of_memory => "OutOfMemory",
        };
    }

    /// Преобразует ошибку `ParseError` в значение `ErrorKind`.
    pub fn fromError(err: ParseError) ErrorKind {
        return switch (err) {
            error.SyntaxError => .syntax_error,
            error.UnexpectedEof => .unexpected_eof,
            error.UnexpectedToken => .unexpected_token,
            error.TrailingData => .trailing_data,
            error.InvalidUtf8 => .invalid_utf8,
            error.InvalidEscape => .invalid_escape,
            error.InvalidSurrogate => .invalid_surrogate,
            error.InvalidNumber => .invalid_number,
            error.TypeMismatch => .type_mismatch,
            error.Overflow => .overflow,
            error.MissingField => .missing_field,
            error.UnknownField => .unknown_field,
            error.DuplicateKey => .duplicate_key,
            error.InvalidEnumTag => .invalid_enum_tag,
            error.LengthMismatch => .length_mismatch,
            error.MaxDepthExceeded => .max_depth_exceeded,
            error.MaxSizeExceeded => .max_size_exceeded,
            error.OutOfMemory => .out_of_memory,
        };
    }
};

/// Человекочитаемый вид JSON-значения или токена, отображаемый в `Diagnostics`.
pub const ValueKind = enum {
    unknown,
    null,
    bool,
    integer,
    float,
    number,
    string,
    array,
    object,
    eof,

    /// Возвращает строковое название типа для сообщений диагностики.
    pub fn name(self: ValueKind) []const u8 {
        return switch (self) {
            .unknown => "unknown",
            .null => "null",
            .bool => "bool",
            .integer => "integer",
            .float => "float",
            .number => "number",
            .string => "string",
            .array => "array",
            .object => "object",
            .eof => "end of input",
        };
    }
};

/// Подробная диагностика ошибки парсинга или валидации.
///
/// Использует фиксированные встроенные буферы и никогда не выделяет память в куче.
/// Передаётся через `ParseOptions.diagnostics`.
///
/// Пример вывода через `{f}`:
/// ```text
/// config.json:12:18
/// TypeMismatch at users[2].age
/// Expected u8, found string.
/// ```
pub const Diagnostics = struct {
    /// Классификация ошибки.
    error_kind: ErrorKind = .none,
    /// Номер строки (с 1).
    line: usize = 1,
    /// Номер столбца в Unicode code points (с 1).
    column: usize = 1,
    /// Байтовое смещение от начала входных данных (с 0).
    offset: usize = 0,
    /// Имя источника, если задано (например, путь к файлу).
    source_name: ?[]const u8 = null,
    /// Ожидаемый тип или синтаксический элемент.
    expected_type: ?[]const u8 = null,
    /// Фактический вид встреченного значения.
    actual_kind: ValueKind = .unknown,
    /// Внутренний буфер пути (максимум 512 байт; длинные пути усекаются без аллокаций).
    path_buf: [512]u8 = undefined,
    /// Длина валидного пути в `path_buf`.
    path_len: usize = 0,
    /// Внутренний буфер текстового сообщения.
    message_buf: [256]u8 = undefined,
    /// Длина текстового сообщения в `message_buf`.
    message_len: usize = 0,

    /// Сбрасывает все поля перед повторным использованием структуры.
    pub fn reset(self: *Diagnostics) void {
        self.error_kind = .none;
        self.line = 1;
        self.column = 1;
        self.offset = 0;
        self.source_name = null;
        self.expected_type = null;
        self.actual_kind = .unknown;
        self.path_len = 0;
        self.message_len = 0;
    }

    /// Возвращает путь до проблемного значения (например, `"users[2].age"`).
    /// Пустая строка означает корневое значение.
    pub fn path(self: *const Diagnostics) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Возвращает дополнительное сообщение об ошибке, если оно было записано.
    pub fn message(self: *const Diagnostics) []const u8 {
        return self.message_buf[0..self.message_len];
    }

    /// Вычисляет 1-based `(line, column)` по байтовому смещению `offset` в `input`.
    /// Вызывается только на пути ошибки, поэтому успешный парсинг не тратит время на подсчёт строк.
    pub fn computeLineCol(input: []const u8, offset: usize) struct { line: usize, column: usize } {
        const clamped = @min(offset, input.len);
        var line: usize = 1;
        var col: usize = 1;
        var i: usize = 0;
        while (i < clamped) : (i += 1) {
            if (input[i] == '\n') {
                line += 1;
                col = 1;
            } else if (input[i] == '\r') {
                line += 1;
                col = 1;
                if (i + 1 < clamped and input[i + 1] == '\n') {
                    i += 1;
                }
            } else {
                // Байты продолжения UTF-8 не увеличивают номер столбца.
                if ((input[i] & 0xC0) != 0x80) {
                    col += 1;
                }
            }
        }
        return .{ .line = line, .column = col };
    }

    /// Записывает форматированное сообщение в `message_buf` (при переполнении безопасно усекается).
    pub fn setMessage(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.message_buf);
        w.print(fmt, args) catch {};
        self.message_len = w.buffered().len;
    }

    /// Форматирует диагностику для вывода через `{f}`.
    pub fn format(self: Diagnostics, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.source_name) |src| {
            try writer.print("{s}:{d}:{d}\n", .{ src, self.line, self.column });
        } else {
            try writer.print("<input>:{d}:{d}\n", .{ self.line, self.column });
        }

        try writer.writeAll(self.error_kind.name());
        const p = self.path();
        if (p.len > 0) {
            try writer.writeAll(" at ");
            try writer.writeAll(p);
        }
        try writer.writeByte('\n');

        if (self.expected_type) |exp| {
            if (self.actual_kind != .unknown) {
                try writer.print("Expected {s}, found {s}.", .{ exp, self.actual_kind.name() });
                return;
            }
            if (self.message_len > 0) {
                try writer.writeAll(self.message());
                return;
            }
            try writer.print("Expected {s}.", .{exp});
            return;
        }
        if (self.message_len > 0) {
            try writer.writeAll(self.message());
        } else if (self.actual_kind != .unknown) {
            try writer.print("Found {s}.", .{self.actual_kind.name()});
        }
    }

    /// Выделяет строку с отформатированной диагностикой. Вызывающий код освобождает её через `allocator.free`.
    pub fn formatAlloc(self: *const Diagnostics, allocator: Allocator) Allocator.Error![]u8 {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        self.format(&aw.writer) catch return error.OutOfMemory;
        return aw.toOwnedSlice();
    }
};

/// Диагностика ошибки при применении RFC 6902 JSON Patch.
/// Использует встроенные буферы и не выделяет память в куче.
pub const PatchDiagnostics = struct {
    /// Индекс операции в массиве патча (с 0).
    op_index: usize = 0,
    /// Название операции (`"add"`, `"remove"`, `"replace"`, `"move"`, `"copy"`, `"test"`).
    op_name: []const u8 = "",
    /// Копия проблемного JSON Pointer.
    path_buf: [256]u8 = undefined,
    /// Длина строки в `path_buf`.
    path_len: usize = 0,
    /// Текстовое описание причины ошибки.
    message_buf: [256]u8 = undefined,
    /// Длина строки в `message_buf`.
    message_len: usize = 0,

    /// Сбрасывает поля перед повторным использованием.
    pub fn reset(self: *PatchDiagnostics) void {
        self.op_index = 0;
        self.op_name = "";
        self.path_len = 0;
        self.message_len = 0;
    }

    /// Возвращает проблемный JSON Pointer.
    pub fn path(self: *const PatchDiagnostics) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// Возвращает сообщение об ошибке.
    pub fn message(self: *const PatchDiagnostics) []const u8 {
        return self.message_buf[0..self.message_len];
    }

    /// Заполняет диагностику для операции с индексом `op_index`.
    pub fn set(
        self: *PatchDiagnostics,
        op_index: usize,
        op_name: []const u8,
        pointer_path: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        self.op_index = op_index;
        self.op_name = op_name;
        const n = @min(pointer_path.len, self.path_buf.len);
        @memcpy(self.path_buf[0..n], pointer_path[0..n]);
        self.path_len = n;
        var w: std.Io.Writer = .fixed(&self.message_buf);
        w.print(fmt, args) catch {};
        self.message_len = w.buffered().len;
    }

    /// Форматирует диагностику патча для вывода через `{f}`.
    pub fn format(self: PatchDiagnostics, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("Patch operation #{d}", .{self.op_index});
        if (self.op_name.len > 0) {
            try writer.print(" ({s})", .{self.op_name});
        }
        const p = self.path();
        if (p.len > 0) {
            try writer.print(" at {s}", .{p});
        }
        if (self.message_len > 0) {
            try writer.print(": {s}", .{self.message()});
        }
    }
};

/// Внутренний стек сегментов пути фиксированной ёмкости.
/// Форматируется в строку только при возникновении ошибки, не замедляя успешный парсинг.
pub const PathTracker = struct {
    pub const max_segments = 128;

    pub const Segment = union(enum) {
        key: []const u8,
        index: usize,
    };

    segments: [max_segments]Segment = undefined,
    len: usize = 0,
    overflowed: usize = 0,

    pub fn pushKey(self: *PathTracker, key: []const u8) void {
        if (self.len < max_segments) {
            self.segments[self.len] = .{ .key = key };
            self.len += 1;
        } else {
            self.overflowed += 1;
        }
    }

    pub fn pushIndex(self: *PathTracker, index: usize) void {
        if (self.len < max_segments) {
            self.segments[self.len] = .{ .index = index };
            self.len += 1;
        } else {
            self.overflowed += 1;
        }
    }

    pub fn pop(self: *PathTracker) void {
        if (self.overflowed > 0) {
            self.overflowed -= 1;
        } else if (self.len > 0) {
            self.len -= 1;
        }
    }

    pub fn writeToBuf(self: *const PathTracker, buf: []u8) usize {
        var w: std.Io.Writer = .fixed(buf);
        for (self.segments[0..self.len], 0..) |seg, i| {
            switch (seg) {
                .key => |k| {
                    if (keyNeedsBrackets(k)) {
                        w.writeAll("[\"") catch break;
                        for (k) |c| {
                            switch (c) {
                                '\\' => w.writeAll("\\\\") catch break,
                                '"' => w.writeAll("\\\"") catch break,
                                else => w.writeByte(c) catch break,
                            }
                        }
                        w.writeAll("\"]") catch break;
                    } else {
                        if (i > 0) w.writeByte('.') catch break;
                        w.writeAll(k) catch break;
                    }
                },
                .index => |idx| {
                    w.print("[{d}]", .{idx}) catch break;
                },
            }
        }
        return w.buffered().len;
    }

    fn keyNeedsBrackets(key: []const u8) bool {
        if (key.len == 0) return true;
        for (key) |c| {
            switch (c) {
                '.', '[', ']', '"', '\'', '\\', ' ', '\t', '\n', '\r' => return true,
                else => {},
            }
        }
        return false;
    }
};

test "diagnostics formatting" {
    const input =
        \\{
        \\  "users": [
        \\    {"age": 1},
        \\    {"age": 2},
        \\    {"age": "eighteen"}
        \\  ]
        \\}
    ;
    var diag: Diagnostics = .{};
    diag.source_name = "config.json";
    diag.error_kind = .type_mismatch;
    const off = std.mem.indexOf(u8, input, "\"eighteen\"").?;
    const lc = Diagnostics.computeLineCol(input, off);
    diag.line = lc.line;
    diag.column = lc.column;
    diag.offset = off;
    diag.expected_type = "u8";
    diag.actual_kind = .string;

    var tracker: PathTracker = .{};
    tracker.pushKey("users");
    tracker.pushIndex(2);
    tracker.pushKey("age");
    diag.path_len = tracker.writeToBuf(&diag.path_buf);

    const formatted = try diag.formatAlloc(std.testing.allocator);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings(
        "config.json:5:13\nTypeMismatch at users[2].age\nExpected u8, found string.",
        formatted,
    );
}
