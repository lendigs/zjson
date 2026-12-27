//! Высокопроизводительный парсер, валидатор и потоковый переформатировщик JSON (RFC 8259).
//!
//! Особенности:
//! - Векторное (`@Vector(16, u8)`) ускоренное сканирование безопасных ASCII-фрагментов строк.
//! - Быстрое целочисленное преобразование без потери точности через `f64` и с поддержкой `-0`.
//! - Нулевые аллокации при валидации и подсчёт строки/столбца только при возникновении ошибки.
//! - Общий интерфейс методов (`peekByte`, `consumeByte`, `peekKind`, `expectColon`, `expectLiteral`,
//!   `scanNumber`, `parseString`, `parseKeyTemp`, `skipValue`, `enterContainer`/`leaveContainer`),
//!   совместимый с инкрементальным `StreamParser`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const options_mod = @import("options.zig");
const diag_mod = @import("diagnostics.zig");
const serializer_mod = @import("serializer.zig");

pub const ParseOptions = options_mod.ParseOptions;
pub const AllocationStrategy = options_mod.AllocationStrategy;
pub const StringifyOptions = options_mod.StringifyOptions;
pub const ParseError = diag_mod.ParseError;
pub const ErrorKind = diag_mod.ErrorKind;
pub const ValueKind = diag_mod.ValueKind;
pub const Diagnostics = diag_mod.Diagnostics;
pub const PathTracker = diag_mod.PathTracker;

const Vec16 = @Vector(16, u8);
const vec_ctrl: Vec16 = @splat(0x20);
const vec_quote: Vec16 = @splat('"');
const vec_backslash: Vec16 = @splat('\\');
const vec_high_bit: Vec16 = @splat(0x80);

/// Находит смещение первого символа `< 0x20`, `'"'`, `'\\'` или `>= 0x80` внутри блока из 16 байт.
/// Возвращает `null`, если все 16 байт — безопасные печатные ASCII-символы.
inline fn findSpecialInChunk16(ptr: *const [16]u8) ?usize {
    const chunk: Vec16 = ptr.*;
    const special = (chunk < vec_ctrl) |
        (chunk == vec_quote) |
        (chunk == vec_backslash) |
        (chunk >= vec_high_bit);
    const mask: u16 = @bitCast(special);
    if (mask == 0) return null;
    return @ctz(mask);
}

/// Результат сканирования числового литерала JSON.
pub const NumberToken = struct {
    /// Исходный срез цифр числа.
    slice: []const u8,
    /// `true`, если литерал содержит дробную точку `.` или экспоненту `e`/`E`.
    is_float: bool,
};

/// Результат разбора строки или ключа объекта.
pub const StringToken = struct {
    /// Декодированное содержимое строки в кодировке UTF-8.
    slice: []const u8,
    /// `true`, если `slice` был выделен через переданный `allocator`.
    allocated: bool,
};

/// Низкоуровневый рекурсивный парсер JSON над полным срезом UTF-8.
///
/// Сам по себе не выделяет память; аллокатор передаётся только в методы,
/// которым необходимо материализовать строки или контейнеры.
pub const Parser = struct {
    /// Исходный JSON-ввод.
    input: []const u8,
    /// Текущая байтовая позиция в `input`.
    pos: usize = 0,
    /// Текущая глубина вложенности контейнеров.
    depth: u32 = 0,
    /// Действующие настройки парсинга.
    options: ParseOptions,
    /// Стек сегментов пути для диагностики (обновляется только при `options.diagnostics != null`).
    path_tracker: PathTracker = .{},

    /// Создаёт парсер над `input` и проверяет ограничение `options.max_size`.
    ///
    /// При переданном `options.diagnostics` очищает его и сохраняет `options.source_name`.
    pub fn init(input: []const u8, options: ParseOptions) ParseError!Parser {
        if (options.diagnostics) |d| {
            d.reset();
            d.source_name = options.source_name;
        }
        var p: Parser = .{
            .input = input,
            .options = options,
        };
        if (options.max_size) |limit| {
            if (input.len > limit) {
                return p.failDetail(error.MaxSizeExceeded, input.len, null, .unknown, "Input size {d} exceeds limit {d}.", .{ input.len, limit });
            }
        }
        return p;
    }

    /// Повторно экспортируемые помощники преобразования чисел для пользовательских хуков `jsonParse`.
    pub const parseNumberToInt = @import("parser.zig").parseNumberToInt;
    pub const parseNumberToFloat = @import("parser.zig").parseNumberToFloat;

    /// Возвращает текущее байтовое смещение во входных данных.
    pub inline fn currentOffset(self: *const Parser) usize {
        return self.pos;
    }

    /// Потребляет один уже просмотренный байт (`peekByte` должен быть вызван ранее).
    pub inline fn consumeByte(self: *Parser) void {
        self.pos += 1;
    }

    /// Возвращает `true`, если активна запись подробной диагностики.
    pub inline fn hasDiag(self: *const Parser) bool {
        return self.options.diagnostics != null;
    }

    /// Добавляет ключ объекта в стек пути диагностики (no-op при отключённой диагностике).
    pub inline fn pushKey(self: *Parser, key: []const u8) void {
        if (self.options.diagnostics != null) {
            self.path_tracker.pushKey(key);
        }
    }

    /// Добавляет индекс массива в стек пути диагностики (no-op при отключённой диагностике).
    pub inline fn pushIndex(self: *Parser, index: usize) void {
        if (self.options.diagnostics != null) {
            self.path_tracker.pushIndex(index);
        }
    }

    /// Удаляет верхний сегмент пути диагностики.
    pub inline fn popPath(self: *Parser) void {
        if (self.options.diagnostics != null) {
            self.path_tracker.pop();
        }
    }

    /// Внутренняя запись диагностики без возврата error-union.
    fn recordDiag(
        self: *Parser,
        err: ParseError,
        offset: usize,
        expected_type: ?[]const u8,
        actual_kind: ValueKind,
    ) void {
        if (self.options.diagnostics) |d| {
            d.error_kind = ErrorKind.fromError(err);
            d.offset = @min(offset, self.input.len);
            const lc = Diagnostics.computeLineCol(self.input, d.offset);
            d.line = lc.line;
            d.column = lc.column;
            d.source_name = self.options.source_name;
            d.expected_type = expected_type;
            d.actual_kind = actual_kind;
            d.path_len = self.path_tracker.writeToBuf(&d.path_buf);
            d.message_len = 0;
        }
    }

    /// Записывает диагностику (если включена) и возвращает ошибку `err`.
    pub fn fail(
        self: *Parser,
        err: ParseError,
        offset: usize,
        expected_type: ?[]const u8,
        actual_kind: ValueKind,
    ) ParseError {
        self.recordDiag(err, offset, expected_type, actual_kind);
        return err;
    }

    /// Записывает диагностику с форматированным пояснением и возвращает ошибку `err`.
    pub fn failDetail(
        self: *Parser,
        err: ParseError,
        offset: usize,
        expected_type: ?[]const u8,
        actual_kind: ValueKind,
        comptime fmt: []const u8,
        args: anytype,
    ) ParseError {
        if (self.options.diagnostics) |d| {
            self.recordDiag(err, offset, expected_type, actual_kind);
            d.setMessage(fmt, args);
        }
        return err;
    }

    /// Пропускает пробельные символы JSON и (при `options.allow_comments = true`) комментарии.
    pub fn skipWhitespace(self: *Parser) ParseError!void {
        const input = self.input;
        var i = self.pos;
        const allow_comments = self.options.allow_comments;

        while (i < input.len) {
            switch (input[i]) {
                ' ', '\t', '\n', '\r' => i += 1,
                '/' => {
                    if (!allow_comments) break;
                    if (i + 1 >= input.len) {
                        self.pos = i;
                        return self.fail(error.SyntaxError, i, null, .unknown);
                    }
                    if (input[i + 1] == '/') {
                        i += 2;
                        while (i < input.len and input[i] != '\n') {
                            const b = input[i];
                            if (b >= 0x80) {
                                i = try self.validateUtf8At(i);
                            } else {
                                i += 1;
                            }
                        }
                    } else if (input[i + 1] == '*') {
                        const start = i;
                        i += 2;
                        var closed = false;
                        while (i < input.len) {
                            if (input[i] == '*' and i + 1 < input.len and input[i + 1] == '/') {
                                i += 2;
                                closed = true;
                                break;
                            }
                            if (input[i] >= 0x80) {
                                i = try self.validateUtf8At(i);
                            } else {
                                i += 1;
                            }
                        }
                        if (!closed) {
                            self.pos = start;
                            return self.failDetail(error.UnexpectedEof, start, null, .eof, "Unterminated block comment.", .{});
                        }
                    } else {
                        break;
                    }
                },
                else => break,
            }
        }
        self.pos = i;
    }

    /// Возвращает следующий непробельный байт без сдвига курсора либо `null` в конце ввода.
    pub fn peekByte(self: *Parser) ParseError!?u8 {
        try self.skipWhitespace();
        if (self.pos >= self.input.len) return null;
        return self.input[self.pos];
    }

    /// Определяет `ValueKind` следующего токена без потребления байтов.
    pub fn peekKind(self: *Parser) ParseError!ValueKind {
        const b = try self.peekByte() orelse return .eof;
        return switch (b) {
            '{' => .object,
            '[' => .array,
            '"' => .string,
            't', 'f' => .bool,
            'n' => .null,
            '-', '0'...'9' => .number,
            else => .unknown,
        };
    }

    /// Проверяет отсутствие лишних непробельных данных после завершения корневого значения.
    pub fn expectEnd(self: *Parser) ParseError!void {
        try self.skipWhitespace();
        if (self.pos != self.input.len) {
            return self.failDetail(
                error.TrailingData,
                self.pos,
                "end of input",
                try self.peekKind(),
                "Unexpected trailing data after JSON value.",
                .{},
            );
        }
    }

    /// Увеличивает счётчик вложенности и проверяет `options.max_depth`.
    pub inline fn enterContainer(self: *Parser) ParseError!void {
        if (self.depth >= self.options.max_depth) {
            return self.failDetail(
                error.MaxDepthExceeded,
                self.pos,
                null,
                .unknown,
                "Maximum nesting depth of {d} exceeded.",
                .{self.options.max_depth},
            );
        }
        self.depth += 1;
    }

    /// Уменьшает счётчик вложенности при выходе из объекта или массива.
    pub inline fn leaveContainer(self: *Parser) void {
        self.depth -= 1;
    }

    /// Потребляет точный литерал (`"true"`, `"false"`, `"null"`).
    pub fn expectLiteral(self: *Parser, comptime lit: []const u8) ParseError!void {
        const start = self.pos;
        if (start + lit.len > self.input.len or !std.mem.eql(u8, self.input[start .. start + lit.len], lit)) {
            return self.failDetail(
                error.SyntaxError,
                start,
                lit,
                .unknown,
                "Invalid literal token.",
                .{},
            );
        }
        self.pos = start + lit.len;
    }

    /// Потребляет двоеточие `:` после ключа объекта.
    pub fn expectColon(self: *Parser) ParseError!void {
        const b = try self.peekByte() orelse {
            return self.failDetail(error.UnexpectedEof, self.pos, "':'", .eof, "Expected ':' after object key.", .{});
        };
        if (b != ':') {
            return self.failDetail(error.SyntaxError, self.pos, "':'", .unknown, "Expected ':' after object key.", .{});
        }
        self.pos += 1;
    }

    /// Проверяет одну последовательность UTF-8 начиная с позиции `idx`.
    inline fn validateUtf8At(self: *Parser, idx: usize) ParseError!usize {
        const input = self.input;
        const seq_len = std.unicode.utf8ByteSequenceLength(input[idx]) catch {
            return self.failDetail(error.InvalidUtf8, idx, "valid UTF-8", .string, "Invalid UTF-8 lead byte.", .{});
        };
        if (idx + seq_len > input.len) {
            return self.failDetail(error.InvalidUtf8, idx, "valid UTF-8", .string, "Truncated UTF-8 sequence.", .{});
        }
        _ = std.unicode.utf8Decode(input[idx .. idx + seq_len]) catch {
            return self.failDetail(error.InvalidUtf8, idx, "valid UTF-8", .string, "Invalid UTF-8 byte sequence.", .{});
        };
        return idx + seq_len;
    }

    /// Разбирает JSON-строку и возвращает срез согласно выбранной `AllocationStrategy`.
    pub fn parseString(self: *Parser, allocator: Allocator, strategy: AllocationStrategy) ParseError![]const u8 {
        const tok = try self.parseStringToken(allocator, strategy, null);
        return tok.slice;
    }

    /// Разбирает ключ объекта с минимальным числом аллокаций.
    ///
    /// Неэкранированные ключи всегда заимствуются напрямую из `input` (0 аллокаций даже в `.copy_strings`).
    /// Экранированные ключи декодируются в `stack_buf`, если помещаются, иначе выделяются через `allocator`.
    pub fn parseKeyTemp(self: *Parser, allocator: Allocator, stack_buf: []u8) ParseError!StringToken {
        return self.parseStringToken(allocator, .borrow_strings, stack_buf);
    }

    fn parseStringToken(
        self: *Parser,
        allocator: Allocator,
        strategy: AllocationStrategy,
        temp_escape_buf: ?[]u8,
    ) ParseError!StringToken {
        const input = self.input;
        const start_quote = self.pos;
        if (start_quote >= input.len) {
            return self.fail(error.UnexpectedEof, start_quote, "string", .eof);
        }
        if (input[start_quote] != '"') {
            return self.fail(error.TypeMismatch, start_quote, "string", try self.peekKind());
        }

        const content_start = start_quote + 1;
        var i = content_start;
        var has_escape = false;

        // Быстрый векторный скан: пропускает блоки по 16 безопасных ASCII-байт.
        while (i < input.len) {
            while (i + 16 <= input.len) {
                if (findSpecialInChunk16(input[i..][0..16])) |off| {
                    i += off;
                    break;
                }
                i += 16;
            }
            if (i >= input.len) break;

            const c = input[i];
            if (c == '"') {
                const raw = input[content_start..i];
                self.pos = i + 1;
                if (!has_escape) {
                    if (strategy == .copy_strings) {
                        const dup = try allocator.dupe(u8, raw);
                        return .{ .slice = dup, .allocated = true };
                    }
                    return .{ .slice = raw, .allocated = false };
                }
                break;
            } else if (c == '\\') {
                has_escape = true;
                break;
            } else if (c < 0x20) {
                return self.failDetail(error.SyntaxError, i, "escaped character", .string, "Unescaped control character 0x{x:0>2} in string.", .{c});
            } else if (c >= 0x80) {
                i = try self.validateUtf8At(i);
            } else {
                i += 1;
            }
        } else {
            return self.failDetail(error.UnexpectedEof, start_quote, "closing '\"'", .eof, "Unterminated string literal.", .{});
        }
        if (!has_escape) {
            return self.failDetail(error.UnexpectedEof, start_quote, "closing '\"'", .eof, "Unterminated string literal.", .{});
        }

        // Медленный путь: строка содержит минимум одну escape-последовательность.
        const prefix = input[content_start..i];
        if (temp_escape_buf) |sbuf| {
            if (try self.decodeEscapedIntoBuf(prefix, i, sbuf)) |decoded_len| {
                return .{ .slice = sbuf[0..decoded_len], .allocated = false };
            }
        }

        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(allocator);
        try list.ensureTotalCapacity(allocator, prefix.len + 16);
        list.appendSliceAssumeCapacity(prefix);

        while (i < input.len) {
            const c = input[i];
            if (c == '"') {
                self.pos = i + 1;
                return .{ .slice = try list.toOwnedSlice(allocator), .allocated = true };
            } else if (c == '\\') {
                const decoded = try self.decodeEscapeSequence(&i);
                try list.appendSlice(allocator, decoded.slice());
            } else if (c < 0x20) {
                return self.failDetail(error.SyntaxError, i, "escaped character", .string, "Unescaped control character 0x{x:0>2} in string.", .{c});
            } else if (c >= 0x80) {
                const next_i = try self.validateUtf8At(i);
                try list.appendSlice(allocator, input[i..next_i]);
                i = next_i;
            } else {
                const run_start = i;
                i += 1;
                while (i < input.len and input[i] >= 0x20 and input[i] < 0x80 and input[i] != '"' and input[i] != '\\') : (i += 1) {}
                try list.appendSlice(allocator, input[run_start..i]);
            }
        }
        return self.failDetail(error.UnexpectedEof, start_quote, "closing '\"'", .eof, "Unterminated string literal.", .{});
    }

    /// Пытается декодировать экранированную строку в `dst`.
    /// Возвращает `null` (не меняя `self.pos`), если буфера недостаточно.
    fn decodeEscapedIntoBuf(self: *Parser, prefix: []const u8, escape_start: usize, dst: []u8) ParseError!?usize {
        if (prefix.len > dst.len) return null;
        @memcpy(dst[0..prefix.len], prefix);
        var out_len = prefix.len;
        var i = escape_start;
        const input = self.input;

        while (i < input.len) {
            const c = input[i];
            if (c == '"') {
                self.pos = i + 1;
                return out_len;
            } else if (c == '\\') {
                const decoded = try self.decodeEscapeSequence(&i);
                const s = decoded.slice();
                if (out_len + s.len > dst.len) return null;
                @memcpy(dst[out_len..][0..s.len], s);
                out_len += s.len;
            } else if (c < 0x20) {
                return self.failDetail(error.SyntaxError, i, "escaped character", .string, "Unescaped control character 0x{x:0>2} in string.", .{c});
            } else if (c >= 0x80) {
                const next_i = try self.validateUtf8At(i);
                const s = input[i..next_i];
                if (out_len + s.len > dst.len) return null;
                @memcpy(dst[out_len..][0..s.len], s);
                out_len += s.len;
                i = next_i;
            } else {
                if (out_len + 1 > dst.len) return null;
                dst[out_len] = c;
                out_len += 1;
                i += 1;
            }
        }
        return self.failDetail(error.UnexpectedEof, self.pos, "closing '\"'", .eof, "Unterminated string literal.", .{});
    }

    const DecodedEscape = struct {
        buf: [4]u8 = undefined,
        len: u8 = 0,

        inline fn slice(self: *const DecodedEscape) []const u8 {
            return self.buf[0..self.len];
        }
    };

    /// Декодирует одну escape-последовательность начиная с `'\\'`.
    /// Продвигает `idx.*` за конец последовательности (включая суррогатную пару).
    fn decodeEscapeSequence(self: *Parser, idx: *usize) ParseError!DecodedEscape {
        const input = self.input;
        const esc_pos = idx.*;
        if (esc_pos + 1 >= input.len) {
            return self.failDetail(error.UnexpectedEof, esc_pos, "escape sequence", .eof, "Incomplete escape sequence.", .{});
        }
        var out: DecodedEscape = .{};
        switch (input[esc_pos + 1]) {
            '"' => {
                out.buf[0] = '"';
                out.len = 1;
                idx.* = esc_pos + 2;
            },
            '\\' => {
                out.buf[0] = '\\';
                out.len = 1;
                idx.* = esc_pos + 2;
            },
            '/' => {
                out.buf[0] = '/';
                out.len = 1;
                idx.* = esc_pos + 2;
            },
            'b' => {
                out.buf[0] = 0x08;
                out.len = 1;
                idx.* = esc_pos + 2;
            },
            'f' => {
                out.buf[0] = 0x0C;
                out.len = 1;
                idx.* = esc_pos + 2;
            },
            'n' => {
                out.buf[0] = '\n';
                out.len = 1;
                idx.* = esc_pos + 2;
            },
            'r' => {
                out.buf[0] = '\r';
                out.len = 1;
                idx.* = esc_pos + 2;
            },
            't' => {
                out.buf[0] = '\t';
                out.len = 1;
                idx.* = esc_pos + 2;
            },
            'u' => {
                const high = try self.parseHex4(esc_pos + 2);
                if (high >= 0xD800 and high <= 0xDBFF) {
                    const low_pos = esc_pos + 6;
                    if (low_pos + 6 > input.len or input[low_pos] != '\\' or input[low_pos + 1] != 'u') {
                        return self.failDetail(error.InvalidSurrogate, esc_pos, "low surrogate \\uDC00..\\uDFFF", .string, "Unpaired high surrogate 0x{X:0>4}.", .{high});
                    }
                    const low = try self.parseHex4(low_pos + 2);
                    if (low < 0xDC00 or low > 0xDFFF) {
                        return self.failDetail(error.InvalidSurrogate, low_pos, "low surrogate \\uDC00..\\uDFFF", .string, "Invalid low surrogate 0x{X:0>4} after high surrogate 0x{X:0>4}.", .{ low, high });
                    }
                    const cp: u21 = 0x10000 + (@as(u21, high - 0xD800) << 10) + @as(u21, low - 0xDC00);
                    out.len = @intCast(std.unicode.utf8Encode(cp, &out.buf) catch {
                        return self.fail(error.InvalidSurrogate, esc_pos, "valid Unicode scalar", .string);
                    });
                    idx.* = low_pos + 6;
                } else if (high >= 0xDC00 and high <= 0xDFFF) {
                    return self.failDetail(error.InvalidSurrogate, esc_pos, "valid Unicode scalar", .string, "Unexpected lone low surrogate 0x{X:0>4}.", .{high});
                } else {
                    out.len = @intCast(std.unicode.utf8Encode(@intCast(high), &out.buf) catch {
                        return self.fail(error.InvalidSurrogate, esc_pos, "valid Unicode scalar", .string);
                    });
                    idx.* = esc_pos + 6;
                }
            },
            else => |bad| {
                return self.failDetail(error.InvalidEscape, esc_pos, "valid escape sequence", .string, "Invalid escape character '\\{c}'.", .{bad});
            },
        }
        return out;
    }

    fn parseHex4(self: *Parser, start: usize) ParseError!u16 {
        const input = self.input;
        if (start + 4 > input.len) {
            return self.failDetail(error.InvalidEscape, start, "4 hex digits", .string, "Truncated \\uXXXX escape sequence.", .{});
        }
        var value: u16 = 0;
        for (input[start .. start + 4]) |c| {
            const digit: u16 = switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => c - 'a' + 10,
                'A'...'F' => c - 'A' + 10,
                else => return self.failDetail(error.InvalidEscape, start, "4 hex digits", .string, "Invalid hex digit '{c}' in \\uXXXX escape.", .{c}),
            };
            value = (value << 4) | digit;
        }
        return value;
    }

    /// Сканирует и строго проверяет числовой литерал JSON по RFC 8259.
    pub fn scanNumber(self: *Parser) ParseError!NumberToken {
        const input = self.input;
        const start = self.pos;
        var i = start;
        if (i >= input.len) {
            return self.fail(error.UnexpectedEof, start, "number", .eof);
        }

        if (input[i] == '-') {
            i += 1;
            if (i >= input.len) {
                return self.failDetail(error.InvalidNumber, start, "number", .number, "Expected digit after '-'.", .{});
            }
        }

        if (input[i] == '0') {
            i += 1;
            // RFC 8259 запрещает ведущие нули вроде `01` и `-00`.
            if (i < input.len and input[i] >= '0' and input[i] <= '9') {
                return self.failDetail(error.InvalidNumber, start, "number", .number, "Leading zeros are not allowed in JSON numbers.", .{});
            }
        } else if (input[i] >= '1' and input[i] <= '9') {
            i += 1;
            while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {}
        } else {
            return self.failDetail(error.InvalidNumber, start, "number", .number, "Invalid JSON number syntax.", .{});
        }

        var is_float = false;

        if (i < input.len and input[i] == '.') {
            is_float = true;
            i += 1;
            if (i >= input.len or input[i] < '0' or input[i] > '9') {
                return self.failDetail(error.InvalidNumber, i, "digit", .number, "Expected digit after decimal point.", .{});
            }
            while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {}
        }

        if (i < input.len and (input[i] == 'e' or input[i] == 'E')) {
            is_float = true;
            i += 1;
            if (i < input.len and (input[i] == '+' or input[i] == '-')) {
                i += 1;
            }
            if (i >= input.len or input[i] < '0' or input[i] > '9') {
                return self.failDetail(error.InvalidNumber, i, "digit", .number, "Expected digit in exponent.", .{});
            }
            while (i < input.len and input[i] >= '0' and input[i] <= '9') : (i += 1) {}
        }

        // Проверяем разделитель после числа: `:` недопустимо, `/` допустимо только при allow_comments.
        if (i < input.len) {
            switch (input[i]) {
                ' ', '\t', '\n', '\r', ',', ']', '}' => {},
                '/' => if (!self.options.allow_comments) {
                    return self.failDetail(error.InvalidNumber, i, "delimiter", .number, "Unexpected character '/' in number.", .{});
                },
                else => return self.failDetail(error.InvalidNumber, i, "delimiter", .number, "Unexpected character '{c}' in number.", .{input[i]}),
            }
        }

        self.pos = i;
        return .{
            .slice = input[start..i],
            .is_float = is_float,
        };
    }

    /// Пропускает и строго валидирует следующее JSON-значение без выделения памяти.
    pub fn skipValue(self: *Parser) ParseError!void {
        const b = try self.peekByte() orelse {
            return self.fail(error.UnexpectedEof, self.pos, "JSON value", .eof);
        };
        switch (b) {
            '{' => {
                try self.enterContainer();
                defer self.leaveContainer();
                self.pos += 1;
                if ((try self.peekByte()) == '}') {
                    self.pos += 1;
                    return;
                }
                while (true) {
                    const nb = try self.peekByte() orelse {
                        return self.fail(error.UnexpectedEof, self.pos, "object key", .eof);
                    };
                    if (nb != '"') {
                        return self.fail(error.SyntaxError, self.pos, "object key string", try self.peekKind());
                    }
                    try self.skipString();
                    try self.expectColon();
                    try self.skipValue();
                    const sep = try self.peekByte() orelse {
                        return self.fail(error.UnexpectedEof, self.pos, "',' or '}'", .eof);
                    };
                    if (sep == ',') {
                        self.pos += 1;
                        if (self.options.allow_trailing_commas and (try self.peekByte()) == '}') {
                            self.pos += 1;
                            return;
                        }
                        continue;
                    }
                    if (sep == '}') {
                        self.pos += 1;
                        return;
                    }
                    return self.fail(error.SyntaxError, self.pos, "',' or '}'", .unknown);
                }
            },
            '[' => {
                try self.enterContainer();
                defer self.leaveContainer();
                self.pos += 1;
                if ((try self.peekByte()) == ']') {
                    self.pos += 1;
                    return;
                }
                while (true) {
                    try self.skipValue();
                    const sep = try self.peekByte() orelse {
                        return self.fail(error.UnexpectedEof, self.pos, "',' or ']'", .eof);
                    };
                    if (sep == ',') {
                        self.pos += 1;
                        if (self.options.allow_trailing_commas and (try self.peekByte()) == ']') {
                            self.pos += 1;
                            return;
                        }
                        continue;
                    }
                    if (sep == ']') {
                        self.pos += 1;
                        return;
                    }
                    return self.fail(error.SyntaxError, self.pos, "',' or ']'", .unknown);
                }
            },
            '"' => try self.skipString(),
            't' => try self.expectLiteral("true"),
            'f' => try self.expectLiteral("false"),
            'n' => try self.expectLiteral("null"),
            '-', '0'...'9' => _ = try self.scanNumber(),
            else => return self.fail(error.SyntaxError, self.pos, "JSON value", .unknown),
        }
    }

    /// Пропускает и строго валидирует строковый литерал без аллокаций (с SIMD-ускорением).
    pub fn skipString(self: *Parser) ParseError!void {
        const input = self.input;
        const start_quote = self.pos;
        if (start_quote >= input.len) {
            return self.fail(error.UnexpectedEof, start_quote, "string", .eof);
        }
        if (input[start_quote] != '"') {
            return self.fail(error.SyntaxError, start_quote, "string", try self.peekKind());
        }
        var i = start_quote + 1;
        while (i < input.len) {
            while (i + 16 <= input.len) {
                if (findSpecialInChunk16(input[i..][0..16])) |off| {
                    i += off;
                    break;
                }
                i += 16;
            }
            if (i >= input.len) break;

            const c = input[i];
            if (c == '"') {
                self.pos = i + 1;
                return;
            } else if (c == '\\') {
                _ = try self.decodeEscapeSequence(&i);
            } else if (c < 0x20) {
                return self.failDetail(error.SyntaxError, i, "escaped character", .string, "Unescaped control character 0x{x:0>2} in string.", .{c});
            } else if (c >= 0x80) {
                i = try self.validateUtf8At(i);
            } else {
                i += 1;
            }
        }
        return self.failDetail(error.UnexpectedEof, start_quote, "closing '\"'", .eof, "Unterminated string literal.", .{});
    }

    /// Потоково переформатирует или минифицирует JSON напрямую в `out`, не создавая DOM в памяти.
    pub fn streamReformat(self: *Parser, out: *std.Io.Writer, fmt_opts: StringifyOptions) (ParseError || std.Io.Writer.Error)!void {
        try self.streamReformatValue(out, fmt_opts, 0);
        try self.expectEnd();
    }

    fn streamReformatValue(
        self: *Parser,
        out: *std.Io.Writer,
        fmt_opts: StringifyOptions,
        indent_level: u32,
    ) (ParseError || std.Io.Writer.Error)!void {
        const b = try self.peekByte() orelse {
            return self.fail(error.UnexpectedEof, self.pos, "JSON value", .eof);
        };
        switch (b) {
            '{' => {
                try self.enterContainer();
                defer self.leaveContainer();
                self.pos += 1;
                if ((try self.peekByte()) == '}') {
                    self.pos += 1;
                    try out.writeAll("{}");
                    return;
                }
                try out.writeByte('{');
                var first = true;
                while (true) {
                    const nb = try self.peekByte() orelse {
                        return self.fail(error.UnexpectedEof, self.pos, "object key", .eof);
                    };
                    if (nb != '"') {
                        return self.fail(error.SyntaxError, self.pos, "object key string", try self.peekKind());
                    }
                    if (!first) try out.writeByte(',');
                    first = false;
                    if (fmt_opts.pretty) try serializer_mod.writeIndentLevel(out, fmt_opts, indent_level + 1);
                    try self.streamReformatString(out, fmt_opts);
                    try self.expectColon();
                    if (fmt_opts.pretty) {
                        try out.writeAll(": ");
                    } else {
                        try out.writeByte(':');
                    }
                    try self.streamReformatValue(out, fmt_opts, indent_level + 1);
                    const sep = try self.peekByte() orelse {
                        return self.fail(error.UnexpectedEof, self.pos, "',' or '}'", .eof);
                    };
                    if (sep == ',') {
                        self.pos += 1;
                        if (self.options.allow_trailing_commas and (try self.peekByte()) == '}') {
                            self.pos += 1;
                            if (fmt_opts.pretty) try serializer_mod.writeIndentLevel(out, fmt_opts, indent_level);
                            try out.writeByte('}');
                            return;
                        }
                        continue;
                    }
                    if (sep == '}') {
                        self.pos += 1;
                        if (fmt_opts.pretty) try serializer_mod.writeIndentLevel(out, fmt_opts, indent_level);
                        try out.writeByte('}');
                        return;
                    }
                    return self.fail(error.SyntaxError, self.pos, "',' or '}'", .unknown);
                }
            },
            '[' => {
                try self.enterContainer();
                defer self.leaveContainer();
                self.pos += 1;
                if ((try self.peekByte()) == ']') {
                    self.pos += 1;
                    try out.writeAll("[]");
                    return;
                }
                try out.writeByte('[');
                var first = true;
                while (true) {
                    if (!first) try out.writeByte(',');
                    first = false;
                    if (fmt_opts.pretty) try serializer_mod.writeIndentLevel(out, fmt_opts, indent_level + 1);
                    try self.streamReformatValue(out, fmt_opts, indent_level + 1);
                    const sep = try self.peekByte() orelse {
                        return self.fail(error.UnexpectedEof, self.pos, "',' or ']'", .eof);
                    };
                    if (sep == ',') {
                        self.pos += 1;
                        if (self.options.allow_trailing_commas and (try self.peekByte()) == ']') {
                            self.pos += 1;
                            if (fmt_opts.pretty) try serializer_mod.writeIndentLevel(out, fmt_opts, indent_level);
                            try out.writeByte(']');
                            return;
                        }
                        continue;
                    }
                    if (sep == ']') {
                        self.pos += 1;
                        if (fmt_opts.pretty) try serializer_mod.writeIndentLevel(out, fmt_opts, indent_level);
                        try out.writeByte(']');
                        return;
                    }
                    return self.fail(error.SyntaxError, self.pos, "',' or ']'", .unknown);
                }
            },
            '"' => try self.streamReformatString(out, fmt_opts),
            't' => {
                try self.expectLiteral("true");
                try out.writeAll("true");
            },
            'f' => {
                try self.expectLiteral("false");
                try out.writeAll("false");
            },
            'n' => {
                try self.expectLiteral("null");
                try out.writeAll("null");
            },
            '-', '0'...'9' => {
                const tok = try self.scanNumber();
                try out.writeAll(tok.slice);
            },
            else => return self.fail(error.SyntaxError, self.pos, "JSON value", .unknown),
        }
    }

    fn streamReformatString(self: *Parser, out: *std.Io.Writer, fmt_opts: StringifyOptions) (ParseError || std.Io.Writer.Error)!void {
        const input = self.input;
        const start_quote = self.pos;
        if (start_quote >= input.len) {
            return self.fail(error.UnexpectedEof, start_quote, "string", .eof);
        }
        if (input[start_quote] != '"') {
            return self.fail(error.SyntaxError, start_quote, "string", try self.peekKind());
        }
        try out.writeByte('"');
        var i = start_quote + 1;
        var span_start = i;
        while (i < input.len) {
            while (i + 16 <= input.len) {
                if (findSpecialInChunk16(input[i..][0..16])) |off| {
                    i += off;
                    break;
                }
                i += 16;
            }
            if (i >= input.len) break;

            const c = input[i];
            if (c == '"') {
                try out.writeAll(input[span_start..i]);
                try out.writeByte('"');
                self.pos = i + 1;
                return;
            } else if (c == '\\') {
                const esc_start = i;
                _ = try self.decodeEscapeSequence(&i);
                if (fmt_opts.escape_unicode) {
                    try out.writeAll(input[span_start..esc_start]);
                    try out.writeAll(input[esc_start..i]);
                    span_start = i;
                }
            } else if (c < 0x20) {
                return self.failDetail(error.SyntaxError, i, "escaped character", .string, "Unescaped control character 0x{x:0>2} in string.", .{c});
            } else if (c >= 0x80) {
                const next_i = try self.validateUtf8At(i);
                if (fmt_opts.escape_unicode) {
                    try out.writeAll(input[span_start..i]);
                    const cp = std.unicode.utf8Decode(input[i..next_i]) catch {
                        return self.fail(error.InvalidUtf8, i, "valid UTF-8", .string);
                    };
                    try writeUnicodeEscape(out, cp);
                    span_start = next_i;
                }
                i = next_i;
            } else {
                i += 1;
            }
        }
        return self.failDetail(error.UnexpectedEof, start_quote, "closing '\"'", .eof, "Unterminated string literal.", .{});
    }
};

/// Записывает Unicode scalar value как `\uXXXX` (или суррогатную пару для `> U+FFFF`).
pub fn writeUnicodeEscape(out: *std.Io.Writer, cp: u21) std.Io.Writer.Error!void {
    if (cp <= 0xFFFF) {
        try out.writeAll("\\u");
        try out.printInt(cp, 16, .lower, .{ .width = 4, .fill = '0' });
    } else {
        const adj = cp - 0x10000;
        const high: u16 = @intCast((adj >> 10) + 0xD800);
        const low: u16 = @intCast((adj & 0x3FF) + 0xDC00);
        try out.writeAll("\\u");
        try out.printInt(high, 16, .lower, .{ .width = 4, .fill = '0' });
        try out.writeAll("\\u");
        try out.printInt(low, 16, .lower, .{ .width = 4, .fill = '0' });
    }
}

/// Проверяет синтаксическую корректность JSON согласно `options` (по умолчанию строгий RFC 8259).
///
/// Не выделяет память в куче. При ошибке и переданном `options.diagnostics` заполняет позицию и описание.
pub fn validate(input: []const u8, options: ParseOptions) ParseError!void {
    var parser = try Parser.init(input, options);
    try parser.skipValue();
    try parser.expectEnd();
}

/// Возвращает `true`, если `input` — строго корректный JSON-документ по RFC 8259.
///
/// Не выделяет память в куче.
pub fn isValid(input: []const u8) bool {
    validate(input, .{}) catch return false;
    return true;
}

/// Преобразует `NumberToken` в точное целое типа `T` без промежуточного округления через `f64`.
///
/// Корректно обрабатывает `-0` (возвращает `0` даже для беззнаковых типов).
/// Возвращает `error.TypeMismatch`, если дробная часть не равна нулю,
/// и `error.Overflow`, если значение выходит за пределы типа `T`.
pub fn parseNumberToInt(comptime T: type, tok: NumberToken) ParseError!T {
    const info = @typeInfo(T);
    comptime {
        if (info != .int and info != .comptime_int) {
            @compileError("parseNumberToInt requires an integer type");
        }
    }
    if (!tok.is_float) {
        const s = tok.slice;
        // Нормализация `-0` для согласованности с `-0.0` и беззнаковыми типами.
        if (s.len == 2 and s[0] == '-' and s[1] == '0') return 0;

        // Быстрый путь для коротких десятичных целых (без лишних проверок std.fmt).
        if (info == .int) {
            const int_info = info.int;
            if (int_info.signedness == .unsigned and int_info.bits >= 8 and s.len > 0 and s.len <= 18 and s[0] != '-') {
                var acc: u64 = 0;
                for (s) |c| {
                    acc = acc * 10 + (c - '0');
                }
                return std.math.cast(T, acc) orelse error.Overflow;
            }
            if (int_info.signedness == .signed and int_info.bits >= 8 and s.len > 0 and s.len <= 18) {
                const neg = s[0] == '-';
                const start: usize = if (neg) 1 else 0;
                if (s.len - start <= 18) {
                    var acc: u64 = 0;
                    for (s[start..]) |c| {
                        acc = acc * 10 + (c - '0');
                    }
                    const signed: i64 = if (neg) -@as(i64, @intCast(acc)) else @intCast(acc);
                    return std.math.cast(T, signed) orelse error.Overflow;
                }
            }
        }
        return std.fmt.parseInt(T, s, 10) catch |err| switch (err) {
            error.Overflow => return error.Overflow,
            error.InvalidCharacter => return error.InvalidNumber,
        };
    }
    return decimalSliceToInt(T, tok.slice);
}

/// Точное преобразование десятичной строки с точкой/экспонентой в целое типа `T` (например, `1.5e2` -> `150`).
/// Никогда не проходит через `f64`, что исключает потерю точности на больших целых числах.
pub fn decimalSliceToInt(comptime T: type, slice: []const u8) ParseError!T {
    if (slice.len == 0) return error.InvalidNumber;
    var i: usize = 0;
    var negative = false;
    if (slice[i] == '-') {
        negative = true;
        i += 1;
        if (i >= slice.len) return error.InvalidNumber;
    }

    const int_start = i;
    while (i < slice.len and slice[i] >= '0' and slice[i] <= '9') : (i += 1) {}
    const int_part = slice[int_start..i];
    if (int_part.len == 0) return error.InvalidNumber;

    var frac_part: []const u8 = "";
    if (i < slice.len and slice[i] == '.') {
        i += 1;
        const frac_start = i;
        while (i < slice.len and slice[i] >= '0' and slice[i] <= '9') : (i += 1) {}
        frac_part = slice[frac_start..i];
        if (frac_part.len == 0) return error.InvalidNumber;
    }

    var exp: i64 = 0;
    if (i < slice.len and (slice[i] == 'e' or slice[i] == 'E')) {
        i += 1;
        var exp_neg = false;
        if (i < slice.len and (slice[i] == '+' or slice[i] == '-')) {
            exp_neg = slice[i] == '-';
            i += 1;
        }
        const exp_start = i;
        while (i < slice.len and slice[i] >= '0' and slice[i] <= '9') : (i += 1) {}
        if (i == exp_start) return error.InvalidNumber;
        const exp_slice = slice[exp_start..i];
        const parsed_exp = std.fmt.parseInt(i64, exp_slice, 10) catch {
            if (allZeroDigits(int_part) and allZeroDigits(frac_part)) return 0;
            return if (exp_neg) error.TypeMismatch else error.Overflow;
        };
        exp = if (exp_neg) -parsed_exp else parsed_exp;
    }
    if (i != slice.len) return error.InvalidNumber;

    const total_digits = int_part.len + frac_part.len;
    var first_nz: usize = 0;
    while (first_nz < total_digits and digitAt(int_part, frac_part, first_nz) == '0') : (first_nz += 1) {}
    if (first_nz == total_digits) return 0;

    var last_nz: usize = total_digits - 1;
    while (last_nz > first_nz and digitAt(int_part, frac_part, last_nz) == '0') : (last_nz -= 1) {}

    const int_len_i64: i64 = @intCast(int_part.len);
    const last_nz_i64: i64 = @intCast(last_nz);
    const trailing_zeros_needed = (int_len_i64 - 1 - last_nz_i64) +| exp;
    if (trailing_zeros_needed < 0) {
        return error.TypeMismatch;
    }

    const info = @typeInfo(T).int;
    if (negative and info.signedness == .unsigned) {
        return error.Overflow;
    }

    const max_mag: u128 = blk: {
        if (info.bits > 128) return error.Overflow;
        if (info.signedness == .unsigned) {
            break :blk std.math.maxInt(T);
        }
        if (negative) {
            break :blk @as(u128, @intCast(-@as(i129, std.math.minInt(T))));
        } else {
            break :blk @intCast(std.math.maxInt(T));
        }
    };

    var mag: u128 = 0;
    var idx = first_nz;
    while (idx <= last_nz) : (idx += 1) {
        const d: u128 = digitAt(int_part, frac_part, idx) - '0';
        mag = std.math.mul(u128, mag, 10) catch return error.Overflow;
        mag = std.math.add(u128, mag, d) catch return error.Overflow;
        if (mag > max_mag) return error.Overflow;
    }

    var z: i64 = 0;
    while (z < trailing_zeros_needed) : (z += 1) {
        mag = std.math.mul(u128, mag, 10) catch return error.Overflow;
        if (mag > max_mag) return error.Overflow;
    }

    if (info.signedness == .unsigned) {
        return @intCast(mag);
    }
    if (negative) {
        if (mag == max_mag) return std.math.minInt(T);
        const pos_i: T = @intCast(mag);
        return -pos_i;
    }
    return @intCast(mag);
}

inline fn digitAt(int_part: []const u8, frac_part: []const u8, idx: usize) u8 {
    return if (idx < int_part.len) int_part[idx] else frac_part[idx - int_part.len];
}

fn allZeroDigits(s: []const u8) bool {
    for (s) |c| {
        if (c != '0') return false;
    }
    return true;
}

/// Преобразует `NumberToken` в число с плавающей точкой типа `T`, отклоняя переполнение в `±Infinity`.
pub fn parseNumberToFloat(comptime T: type, tok: NumberToken) ParseError!T {
    const val = std.fmt.parseFloat(T, tok.slice) catch return error.InvalidNumber;
    if (!std.math.isFinite(val)) return error.Overflow;
    return val;
}

test "parser strict RFC 8259 validation" {
    try std.testing.expect(isValid("null"));
    try std.testing.expect(isValid("true"));
    try std.testing.expect(isValid("false"));
    try std.testing.expect(isValid("0"));
    try std.testing.expect(isValid("-0"));
    try std.testing.expect(isValid("123.456e-7"));
    try std.testing.expect(isValid("\"hello\\n\\uD83D\\uDE00\""));
    try std.testing.expect(isValid("\"long safe ascii string over 32 bytes long for SIMD scan\""));
    try std.testing.expect(isValid("  { \"a\": [1, 2, {}] } \r\n"));

    try std.testing.expect(!isValid(""));
    try std.testing.expect(!isValid("   "));
    try std.testing.expect(!isValid("01"));
    try std.testing.expect(!isValid("-01"));
    try std.testing.expect(!isValid("+1"));
    try std.testing.expect(!isValid(".5"));
    try std.testing.expect(!isValid("1."));
    try std.testing.expect(!isValid("1e"));
    try std.testing.expect(!isValid("1:2"));
    try std.testing.expect(!isValid("1/2"));
    try std.testing.expect(!isValid("NaN"));
    try std.testing.expect(!isValid("Infinity"));
    try std.testing.expect(!isValid("-Infinity"));
    try std.testing.expect(!isValid("[1,]"));
    try std.testing.expect(!isValid("{\"a\":1,}"));
    try std.testing.expect(!isValid("1 2"));
    try std.testing.expect(!isValid("\"raw\nnewline\""));
    try std.testing.expect(!isValid("\"\\x20\""));
    try std.testing.expect(!isValid("\"\\uD800\""));
    try std.testing.expect(!isValid("\"\\uDC00\""));
    try std.testing.expect(!isValid("\"\\uD800\\u0041\""));
    try std.testing.expect(!isValid("// comment\n1"));
    try std.testing.expect(!isValid("/* comment */ 1"));
    try std.testing.expect(!isValid("\"\xff\""));
}

test "parser exact decimal integer conversion and negative zero" {
    try std.testing.expectEqual(@as(u8, 0), try parseNumberToInt(u8, .{ .slice = "-0", .is_float = false }));
    try std.testing.expectEqual(@as(u32, 0), try parseNumberToInt(u32, .{ .slice = "-0", .is_float = false }));
    try std.testing.expectEqual(@as(i64, 0), try parseNumberToInt(i64, .{ .slice = "-0", .is_float = false }));
    try std.testing.expectEqual(@as(u8, 42), try decimalSliceToInt(u8, "42.0"));
    try std.testing.expectEqual(@as(i32, 150), try decimalSliceToInt(i32, "1.5e2"));
    try std.testing.expectEqual(@as(i64, 0), try decimalSliceToInt(i64, "-0.0e100000"));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), try decimalSliceToInt(i64, "9223372036854775807.0"));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), try decimalSliceToInt(i64, "-9223372036854775808.0"));
    try std.testing.expectEqual(@as(u64, 9007199254740993), try decimalSliceToInt(u64, "9007199254740993.0"));
    try std.testing.expectError(error.TypeMismatch, decimalSliceToInt(i32, "1.5"));
    try std.testing.expectError(error.Overflow, decimalSliceToInt(u8, "256.0"));
    try std.testing.expectError(error.Overflow, decimalSliceToInt(u8, "-1.0"));
}
