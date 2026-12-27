//! Потоковый JSON-писатель и экранирование строк согласно RFC 8259.
//!
//! Использует векторное сканирование (`@Vector(16, u8)`) для быстрого копирования
//! длинных ASCII-участков без специальных символов и общую функцию вывода отступов,
//! переиспользуемую парсером при потоковом переформатировании.

const std = @import("std");
const Allocator = std.mem.Allocator;
const options_mod = @import("options.zig");
const diag_mod = @import("diagnostics.zig");
const parser_mod = @import("parser.zig");
const reflection_mod = @import("reflection.zig");

pub const StringifyOptions = options_mod.StringifyOptions;
pub const StringifyError = diag_mod.StringifyError;

const space_indent: [64]u8 = @splat(' ');
const tab_indent: [32]u8 = @splat('\t');

const Vec16 = @Vector(16, u8);
const vec_ctrl: Vec16 = @splat(0x20);
const vec_quote: Vec16 = @splat('"');
const vec_backslash: Vec16 = @splat('\\');
const vec_high_bit: Vec16 = @splat(0x80);

/// Находит первый байт `< 0x20`, `'"'`, `'\\'` или `>= 0x80` в блоке из 16 байт.
inline fn findEscapeOrNonAscii16(ptr: *const [16]u8) ?usize {
    const chunk: Vec16 = ptr.*;
    const special = (chunk < vec_ctrl) |
        (chunk == vec_quote) |
        (chunk == vec_backslash) |
        (chunk >= vec_high_bit);
    const mask: u16 = @bitCast(special);
    if (mask == 0) return null;
    return @ctz(mask);
}

/// Записывает перевод строки и отступ для заданного уровня вложенности.
/// Используется как `Writer`, так и потоковым `Parser.streamReformat`.
pub fn writeIndentLevel(out: *std.Io.Writer, options: StringifyOptions, level: u32) std.Io.Writer.Error!void {
    try out.writeByte('\n');
    var remaining: usize = @as(usize, level) * @as(usize, options.indent_size);
    if (remaining == 0) return;

    if (options.indent_char == ' ') {
        while (remaining >= space_indent.len) : (remaining -= space_indent.len) {
            try out.writeAll(&space_indent);
        }
        if (remaining > 0) try out.writeAll(space_indent[0..remaining]);
    } else if (options.indent_char == '\t') {
        while (remaining >= tab_indent.len) : (remaining -= tab_indent.len) {
            try out.writeAll(&tab_indent);
        }
        if (remaining > 0) try out.writeAll(tab_indent[0..remaining]);
    } else {
        try out.splatByteAll(options.indent_char, remaining);
    }
}

/// Низкоуровневый потоковый JSON-писатель поверх любого `*std.Io.Writer`.
///
/// Подходит для пользовательских хуков `jsonStringify` и потоковой генерации
/// больших JSON-документов без буферизации всей строки в памяти.
pub const Writer = struct {
    /// Целевой поток вывода.
    out: *std.Io.Writer,
    /// Настройки форматирования и экранирования.
    options: StringifyOptions = .{},
    /// Необязательный аллокатор для временного буфера сортировки ключей больших динамических объектов (`> 64` ключей).
    /// Для структур сортировка выполняется в `comptime`; для объектов `<= 64` ключей — на стеке.
    allocator: ?Allocator = null,
    /// Текущая глубина вложенности.
    indent_level: u32 = 0,
    /// Внутреннее состояние расстановки разделителей.
    state: State = .start,

    /// Позиция в грамматике JSON-потока.
    pub const State = enum {
        start,
        first,
        comma,
        colon,
    };

    /// Создаёт писатель поверх `out`.
    pub fn init(out: *std.Io.Writer, options: StringifyOptions, allocator: ?Allocator) Writer {
        return .{
            .out = out,
            .options = options,
            .allocator = allocator,
        };
    }

    /// Открывает JSON-объект `{`.
    pub fn beginObject(self: *Writer) StringifyError!void {
        try self.beforeValue();
        try self.out.writeByte('{');
        self.indent_level += 1;
        self.state = .first;
    }

    /// Закрывает JSON-объект `}`.
    pub fn endObject(self: *Writer) StringifyError!void {
        self.indent_level -= 1;
        if (self.options.pretty and self.state == .comma) {
            try writeIndentLevel(self.out, self.options, self.indent_level);
        }
        try self.out.writeByte('}');
        self.state = .comma;
    }

    /// Записывает имя поля объекта с экранированием и подготавливает разделитель `:`.
    pub fn objectField(self: *Writer, key: []const u8) StringifyError!void {
        try self.beforeValue();
        try writeJsonString(self.out, key, self.options.escape_unicode);
        self.state = .colon;
    }

    /// Открывает JSON-массив `[`.
    pub fn beginArray(self: *Writer) StringifyError!void {
        try self.beforeValue();
        try self.out.writeByte('[');
        self.indent_level += 1;
        self.state = .first;
    }

    /// Закрывает JSON-массив `]`.
    pub fn endArray(self: *Writer) StringifyError!void {
        self.indent_level -= 1;
        if (self.options.pretty and self.state == .comma) {
            try writeIndentLevel(self.out, self.options, self.indent_level);
        }
        try self.out.writeByte(']');
        self.state = .comma;
    }

    /// Записывает литерал `null`.
    pub fn writeNull(self: *Writer) StringifyError!void {
        try self.beforeValue();
        try self.out.writeAll("null");
        self.state = .comma;
    }

    /// Записывает литерал `true` или `false`.
    pub fn writeBool(self: *Writer, b: bool) StringifyError!void {
        try self.beforeValue();
        try self.out.writeAll(if (b) "true" else "false");
        self.state = .comma;
    }

    /// Записывает целое число.
    pub fn writeInt(self: *Writer, v: anytype) StringifyError!void {
        try self.beforeValue();
        try self.out.print("{d}", .{v});
        self.state = .comma;
    }

    /// Записывает число с плавающей точкой; отклоняет `NaN` и `±Infinity` с `error.InvalidFloat`.
    pub fn writeFloat(self: *Writer, v: anytype) StringifyError!void {
        const T = @TypeOf(v);
        const f = if (T == comptime_float) @as(f64, v) else v;
        if (!std.math.isFinite(f)) {
            return error.InvalidFloat;
        }
        try self.beforeValue();
        try self.out.print("{}", .{f});
        self.state = .comma;
    }

    /// Записывает экранированную JSON-строку. Проверяет корректность UTF-8.
    pub fn writeString(self: *Writer, s: []const u8) StringifyError!void {
        try self.beforeValue();
        try writeJsonString(self.out, s, self.options.escape_unicode);
        self.state = .comma;
    }

    /// Записывает уже валидный сырой JSON-токен с расстановкой запятых/двоеточий/отступов.
    pub fn writeRaw(self: *Writer, raw_json: []const u8) StringifyError!void {
        try self.beforeValue();
        try self.out.writeAll(raw_json);
        self.state = .comma;
    }

    /// Сериализует любое поддерживаемое значение Zig (включая `Value` и `Document`).
    pub fn write(self: *Writer, value: anytype) StringifyError!void {
        return reflection_mod.stringifyTyped(self, value);
    }

    inline fn beforeValue(self: *Writer) StringifyError!void {
        switch (self.state) {
            .start => {},
            .first => {
                if (self.options.pretty) try writeIndentLevel(self.out, self.options, self.indent_level);
            },
            .comma => {
                try self.out.writeByte(',');
                if (self.options.pretty) try writeIndentLevel(self.out, self.options, self.indent_level);
            },
            .colon => {
                if (self.options.pretty) {
                    try self.out.writeAll(": ");
                } else {
                    try self.out.writeByte(':');
                }
            },
        }
    }
};

/// Записывает строку `s` в двойных кавычках с экранированием по RFC 8259.
///
/// Проверяет корректность UTF-8 как при `escape_unicode = true`, так и при `false`,
/// возвращая `error.InvalidUtf8` на битых байтовых последовательностях.
pub fn writeJsonString(out: *std.Io.Writer, s: []const u8, escape_unicode: bool) StringifyError!void {
    try out.writeByte('"');
    var start: usize = 0;
    var i: usize = 0;
    var seen_non_ascii = false;

    while (i < s.len) {
        while (i + 16 <= s.len) {
            if (findEscapeOrNonAscii16(s[i..][0..16])) |off| {
                i += off;
                break;
            }
            i += 16;
        }
        if (i >= s.len) break;

        const c = s[i];
        if (c < 0x20 or c == '"' or c == '\\') {
            try out.writeAll(s[start..i]);
            try writeControlOrSpecial(out, c);
            i += 1;
            start = i;
        } else if (c >= 0x80) {
            if (escape_unicode) {
                try out.writeAll(s[start..i]);
                const seq_len = std.unicode.utf8ByteSequenceLength(c) catch return error.InvalidUtf8;
                if (i + seq_len > s.len) return error.InvalidUtf8;
                const cp = std.unicode.utf8Decode(s[i .. i + seq_len]) catch return error.InvalidUtf8;
                try parser_mod.writeUnicodeEscape(out, cp);
                i += seq_len;
                start = i;
            } else {
                seen_non_ascii = true;
                i += 1;
            }
        } else {
            i += 1;
        }
    }
    if (seen_non_ascii and !std.unicode.utf8ValidateSlice(s)) {
        return error.InvalidUtf8;
    }
    try out.writeAll(s[start..]);
    try out.writeByte('"');
}

fn writeControlOrSpecial(out: *std.Io.Writer, c: u8) std.Io.Writer.Error!void {
    switch (c) {
        '"' => try out.writeAll("\\\""),
        '\\' => try out.writeAll("\\\\"),
        0x08 => try out.writeAll("\\b"),
        0x0C => try out.writeAll("\\f"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        '\t' => try out.writeAll("\\t"),
        else => {
            try out.writeAll("\\u00");
            const hex = "0123456789abcdef";
            try out.writeAll(&.{ hex[c >> 4], hex[c & 0x0F] });
        },
    }
}

/// Сериализует `value` напрямую в поток `out`.
pub fn writeValue(
    out: *std.Io.Writer,
    value: anytype,
    options: StringifyOptions,
    allocator: ?Allocator,
) StringifyError!void {
    var jw = Writer.init(out, options, allocator);
    try jw.write(value);
}

/// Сериализует `value` в новый срез UTF-8. Вызывающий код владеет памятью и освобождает её через `allocator.free`.
pub fn stringifyAlloc(
    allocator: Allocator,
    value: anytype,
    options: StringifyOptions,
) StringifyError![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    writeValue(&aw.writer, value, options, allocator) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return aw.toOwnedSlice();
}

/// Адаптер для форматирования JSON через `std.fmt` с спецификатором `{f}`.
pub fn Formatter(comptime T: type) type {
    return struct {
        value: T,
        options: StringifyOptions = .{},

        /// Выводит JSON-представление значения в `writer`.
        pub fn format(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            writeValue(writer, self.value, self.options, null) catch return error.WriteFailed;
        }
    };
}

test "writeJsonString escaping, SIMD, and unicode" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);

    try writeJsonString(&w, "a\"b\\c\nd\te\x01", false);
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\nd\\te\\u0001\"", w.buffered());

    w.end = 0;
    try writeJsonString(&w, "Привет 😀", true);
    try std.testing.expectEqualStrings("\"\\u041f\\u0440\\u0438\\u0432\\u0435\\u0442 \\ud83d\\ude00\"", w.buffered());

    w.end = 0;
    try writeJsonString(&w, "a very long safe ascii string without escapes or unicode!", false);
    try std.testing.expectEqualStrings("\"a very long safe ascii string without escapes or unicode!\"", w.buffered());

    w.end = 0;
    try std.testing.expectError(error.InvalidUtf8, writeJsonString(&w, "\xff", false));
    w.end = 0;
    try std.testing.expectError(error.InvalidUtf8, writeJsonString(&w, "\xff", true));
}
