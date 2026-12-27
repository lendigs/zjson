//! Настоящий инкрементальный потоковый парсер JSON (`StreamParser`) и итератор
//! больших JSON-массивов (`ArrayIterator`) поверх `*std.Io.Reader`.
//!
//! Не загружает весь входной поток в память. Корректно обрабатывает разрывы буфера
//! в любой позиции: внутри многобайтового символа UTF-8, строки, escape-последовательности,
//! `\uXXXX`, суррогатной пары, числа, экспоненты, литералов `true`/`false`/`null` и комментариев.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const options_mod = @import("options.zig");
const diag_mod = @import("diagnostics.zig");
const parser_mod = @import("parser.zig");
const reflection_mod = @import("reflection.zig");
const value_mod = @import("value.zig");

pub const ParseOptions = options_mod.ParseOptions;
pub const StreamOptions = options_mod.StreamOptions;
pub const AllocationStrategy = options_mod.AllocationStrategy;
pub const ParseError = diag_mod.ParseError;
pub const ErrorKind = diag_mod.ErrorKind;
pub const ValueKind = diag_mod.ValueKind;
pub const Diagnostics = diag_mod.Diagnostics;
pub const PathTracker = diag_mod.PathTracker;
pub const NumberToken = parser_mod.NumberToken;
pub const StringToken = parser_mod.StringToken;
pub const Parsed = reflection_mod.Parsed;

/// Ошибка потокового парсинга (включая ошибки чтения из `*std.Io.Reader`).
pub const StreamError = ParseError || Io.Reader.Error;

/// Читает доступную порцию байт (>= 1) из `reader` в `dst` без требования заполнить весь `dst`.
///
/// Возвращает `0` только при реальном EOF (`error.EndOfStream`).
/// Учитывает контракт `std.Io.Reader.VTable.readVec`: возврат `0` сам по себе не означает EOF,
/// так как реализация могла записать данные во внутренний `reader.buffer`.
pub fn readAvailable(reader: *Io.Reader, dst: []u8) Io.Reader.ShortError!usize {
    std.debug.assert(dst.len > 0);
    while (true) {
        const buffered = reader.buffered();
        if (buffered.len > 0) {
            const copy_len = @min(buffered.len, dst.len);
            @memcpy(dst[0..copy_len], buffered[0..copy_len]);
            reader.toss(copy_len);
            return copy_len;
        }
        var vec = [1][]u8{dst};
        const n = reader.readVec(&vec) catch |err| switch (err) {
            error.EndOfStream => return 0,
            error.ReadFailed => return error.ReadFailed,
        };
        if (n > 0) return n;
        // n == 0 не означает EOF: данные могли попасть в reader.buffer.
    }
}

/// Инкрементальный парсер JSON поверх `*std.Io.Reader`.
///
/// Поддерживает тот же протокол методов, что и `Parser`, поэтому переиспользует
/// всю логику типизированной рефлексии и динамического `Value` без дублирования.
/// Все возвращаемые строки принудительно копируются (`allocation = .copy_strings`),
/// так как внутренний буфер чтения перезаписывается.
pub const StreamParser = struct {
    reader: *Io.Reader,
    backing_allocator: Allocator,
    buf: []u8,
    pos: usize = 0,
    end: usize = 0,
    eof: bool = false,
    io_err: ?Io.Reader.Error = null,

    total_bytes: usize = 0,
    line: usize = 1,
    col: usize = 1,
    prev_was_cr: bool = false,
    depth: u32 = 0,

    max_total_bytes: ?usize,
    max_token_bytes: usize,
    options: ParseOptions,
    path_tracker: PathTracker = .{},

    /// Переиспользуемый буфер для чисел и временных строк (ключи, валидация).
    token_buf: std.ArrayList(u8) = .empty,

    /// Создаёт потоковый парсер с внутренним буфером размера `stream_options.buffer_size` (минимум 1).
    pub fn init(
        backing_allocator: Allocator,
        reader: *Io.Reader,
        stream_options: StreamOptions,
    ) Allocator.Error!StreamParser {
        const buf_size = @max(@as(usize, 1), stream_options.buffer_size);
        const buf = try backing_allocator.alloc(u8, buf_size);

        var parse_opts = stream_options.parse;
        parse_opts.allocation = .copy_strings; // В потоке нельзя безопасно заимствовать перезаписываемый буфер.
        if (parse_opts.diagnostics) |d| {
            d.reset();
            d.source_name = parse_opts.source_name;
        }

        return .{
            .reader = reader,
            .backing_allocator = backing_allocator,
            .buf = buf,
            .max_total_bytes = stream_options.parse.max_size,
            .max_token_bytes = stream_options.max_token_bytes,
            .options = parse_opts,
        };
    }

    /// Освобождает внутренний буфер чтения и рабочий буфер токенов.
    pub fn deinit(self: *StreamParser) void {
        self.token_buf.deinit(self.backing_allocator);
        self.backing_allocator.free(self.buf);
        self.* = undefined;
    }

    /// Возвращает текущее суммарное смещение в байтах от начала потока.
    pub inline fn currentOffset(self: *const StreamParser) usize {
        return self.total_bytes;
    }

    /// Возвращает последний возникший сбой чтения I/O (если парсер вернул `error.UnexpectedEof` или `error.SyntaxError` из-за `ReadFailed`).
    pub inline fn readError(self: *const StreamParser) ?Io.Reader.Error {
        return self.io_err;
    }

    /// Заполняет внутренний буфер следующей доступной порцией байт из `reader` без ожидания заполнения всего буфера.
    fn refill(self: *StreamParser) ParseError!void {
        if (self.eof) return;
        self.pos = 0;
        self.end = 0;
        const n = readAvailable(self.reader, self.buf) catch |err| {
            self.io_err = err;
            self.eof = true;
            return self.failDetail(error.UnexpectedEof, self.total_bytes, null, .eof, "Stream read failed.", .{});
        };
        if (n == 0) {
            self.eof = true;
            return;
        }
        if (self.max_total_bytes) |limit| {
            const next_total = std.math.add(usize, self.total_bytes, n) catch {
                self.eof = true;
                return self.failDetail(error.MaxSizeExceeded, self.total_bytes, null, .unknown, "Stream exceeds max_size limit ({d} bytes).", .{limit});
            };
            // Проверяем по фактическому потреблению (bytes read up to current refill + remaining).
            if (next_total > limit) {
                self.end = n;
                self.eof = true;
                return self.failDetail(error.MaxSizeExceeded, limit, null, .unknown, "Stream exceeds max_size limit ({d} bytes).", .{limit});
            }
        }
        self.end = n;
    }

    /// Возвращает текущий сырой байт (с учётом пробелов) без продвижения курсора, либо `null` в конце потока.
    inline fn peekRaw(self: *StreamParser) ParseError!?u8 {
        if (self.pos >= self.end) {
            try self.refill();
            if (self.pos >= self.end) return null;
        }
        return self.buf[self.pos];
    }

    /// Потребляет текущий сырой байт и обновляет `(total_bytes, line, col)`.
    inline fn advanceRaw(self: *StreamParser, b: u8) void {
        self.pos += 1;
        self.total_bytes += 1;
        if (b == '\n') {
            if (!self.prev_was_cr) {
                self.line += 1;
                self.col = 1;
            }
            self.prev_was_cr = false;
        } else if (b == '\r') {
            self.line += 1;
            self.col = 1;
            self.prev_was_cr = true;
        } else {
            self.prev_was_cr = false;
            if ((b & 0xC0) != 0x80) {
                self.col += 1;
            }
        }
    }

    /// Потребляет один уже просмотренный байт (`peekByte` гарантирует наличие байта в буфере).
    pub inline fn consumeByte(self: *StreamParser) void {
        if (self.pos < self.end) {
            self.advanceRaw(self.buf[self.pos]);
        }
    }

    /// Читает и потребляет один сырой байт либо возвращает `null` при EOF.
    inline fn nextRaw(self: *StreamParser) ParseError!?u8 {
        const b = try self.peekRaw() orelse return null;
        self.advanceRaw(b);
        return b;
    }

    /// Проверяет предел длины одного токена.
    inline fn checkTokenLen(self: *StreamParser, current_len: usize, extra: usize) ParseError!void {
        if (current_len +| extra > self.max_token_bytes) {
            return self.failDetail(
                error.MaxSizeExceeded,
                self.total_bytes,
                null,
                .unknown,
                "Token exceeds max_token_bytes limit ({d} bytes).",
                .{self.max_token_bytes},
            );
        }
    }

    /// Добавляет ключ в стек пути диагностики.
    pub inline fn pushKey(self: *StreamParser, key: []const u8) void {
        if (self.options.diagnostics != null) self.path_tracker.pushKey(key);
    }

    /// Добавляет индекс массива в стек пути диагностики.
    pub inline fn pushIndex(self: *StreamParser, index: usize) void {
        if (self.options.diagnostics != null) self.path_tracker.pushIndex(index);
    }

    /// Снимает верхний сегмент пути диагностики.
    pub inline fn popPath(self: *StreamParser) void {
        if (self.options.diagnostics != null) self.path_tracker.pop();
    }

    fn recordDiag(
        self: *StreamParser,
        err: ParseError,
        offset: usize,
        expected_type: ?[]const u8,
        actual_kind: ValueKind,
    ) void {
        if (self.options.diagnostics) |d| {
            d.error_kind = ErrorKind.fromError(err);
            d.offset = offset;
            d.line = self.line;
            d.column = self.col;
            d.source_name = self.options.source_name;
            d.expected_type = expected_type;
            d.actual_kind = actual_kind;
            d.path_len = self.path_tracker.writeToBuf(&d.path_buf);
            d.message_len = 0;
        }
    }

    /// Записывает диагностику (если включена) и возвращает `err`.
    pub fn fail(
        self: *StreamParser,
        err: ParseError,
        offset: usize,
        expected_type: ?[]const u8,
        actual_kind: ValueKind,
    ) ParseError {
        self.recordDiag(err, offset, expected_type, actual_kind);
        return err;
    }

    /// Записывает диагностику с дополнительным сообщением и возвращает `err`.
    pub fn failDetail(
        self: *StreamParser,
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

    /// Пропускает пробелы и (при `options.allow_comments = true`) комментарии.
    pub fn skipWhitespace(self: *StreamParser) ParseError!void {
        while (true) {
            const b = try self.peekRaw() orelse return;
            switch (b) {
                ' ', '\t', '\n', '\r' => self.advanceRaw(b),
                '/' => {
                    if (!self.options.allow_comments) return;
                    self.advanceRaw(b);
                    const next_b = try self.peekRaw() orelse {
                        return self.fail(error.SyntaxError, self.total_bytes, null, .unknown);
                    };
                    if (next_b == '/') {
                        self.advanceRaw(next_b);
                        while (try self.nextRaw()) |cb| {
                            if (cb == '\n') break;
                            if (cb >= 0x80) try self.validateUtf8Continuation(cb);
                        }
                    } else if (next_b == '*') {
                        self.advanceRaw(next_b);
                        var prev_star = false;
                        var closed = false;
                        while (try self.nextRaw()) |cb| {
                            if (prev_star and cb == '/') {
                                closed = true;
                                break;
                            }
                            if (cb >= 0x80) {
                                try self.validateUtf8Continuation(cb);
                                prev_star = false;
                            } else {
                                prev_star = cb == '*';
                            }
                        }
                        if (!closed) {
                            return self.failDetail(error.UnexpectedEof, self.total_bytes, null, .eof, "Unterminated block comment.", .{});
                        }
                    } else {
                        return self.fail(error.SyntaxError, self.total_bytes, null, .unknown);
                    }
                },
                else => return,
            }
        }
    }

    /// Возвращает следующий непробельный байт без потребления либо `null` при EOF.
    pub fn peekByte(self: *StreamParser) ParseError!?u8 {
        try self.skipWhitespace();
        return self.peekRaw();
    }

    /// Определяет `ValueKind` следующего токена.
    pub fn peekKind(self: *StreamParser) ParseError!ValueKind {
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

    /// Проверяет отсутствие лишних непробельных байт после завершения JSON-значения.
    pub fn expectEnd(self: *StreamParser) ParseError!void {
        try self.skipWhitespace();
        if ((try self.peekRaw()) != null) {
            return self.failDetail(error.TrailingData, self.total_bytes, "end of input", try self.peekKind(), "Unexpected trailing data after JSON value.", .{});
        }
    }

    /// Проверяет и увеличивает глубину вложенности.
    pub inline fn enterContainer(self: *StreamParser) ParseError!void {
        if (self.depth >= self.options.max_depth) {
            return self.failDetail(error.MaxDepthExceeded, self.total_bytes, null, .unknown, "Maximum nesting depth of {d} exceeded.", .{self.options.max_depth});
        }
        self.depth += 1;
    }

    /// Уменьшает глубину вложенности.
    pub inline fn leaveContainer(self: *StreamParser) void {
        self.depth -= 1;
    }

    /// Потребляет литерал (`"true"`, `"false"`, `"null"`), корректно пересекая границы буфера.
    pub fn expectLiteral(self: *StreamParser, comptime lit: []const u8) ParseError!void {
        const start = self.total_bytes;
        inline for (lit) |expected| {
            const b = try self.nextRaw() orelse {
                return self.failDetail(error.SyntaxError, start, lit, .eof, "Incomplete literal token.", .{});
            };
            if (b != expected) {
                return self.failDetail(error.SyntaxError, start, lit, .unknown, "Invalid literal token.", .{});
            }
        }
    }

    /// Потребляет двоеточие `:` после ключа объекта.
    pub fn expectColon(self: *StreamParser) ParseError!void {
        const b = try self.peekByte() orelse {
            return self.failDetail(error.UnexpectedEof, self.total_bytes, "':'", .eof, "Expected ':' after object key.", .{});
        };
        if (b != ':') {
            return self.failDetail(error.SyntaxError, self.total_bytes, "':'", .unknown, "Expected ':' after object key.", .{});
        }
        self.advanceRaw(b);
    }

    /// Читает оставшиеся байты многобайтовой последовательности UTF-8 (начиная с `lead >= 0x80`)
    /// и проверяет её корректность.
    fn readUtf8Seq(self: *StreamParser, lead: u8) ParseError!struct { buf: [4]u8, len: u8 } {
        const seq_len = std.unicode.utf8ByteSequenceLength(lead) catch {
            return self.failDetail(error.InvalidUtf8, self.total_bytes - 1, "valid UTF-8", .string, "Invalid UTF-8 lead byte.", .{});
        };
        var out: [4]u8 = undefined;
        out[0] = lead;
        var k: usize = 1;
        while (k < seq_len) : (k += 1) {
            out[k] = try self.nextRaw() orelse {
                return self.failDetail(error.InvalidUtf8, self.total_bytes, "valid UTF-8", .eof, "Truncated UTF-8 sequence.", .{});
            };
        }
        _ = std.unicode.utf8Decode(out[0..seq_len]) catch {
            return self.failDetail(error.InvalidUtf8, self.total_bytes, "valid UTF-8", .string, "Invalid UTF-8 byte sequence.", .{});
        };
        return .{ .buf = out, .len = @intCast(seq_len) };
    }

    fn validateUtf8Continuation(self: *StreamParser, lead: u8) ParseError!void {
        _ = try self.readUtf8Seq(lead);
    }

    fn readHex4(self: *StreamParser) ParseError!u16 {
        var value: u16 = 0;
        for (0..4) |_| {
            const c = try self.nextRaw() orelse {
                return self.failDetail(error.InvalidEscape, self.total_bytes, "4 hex digits", .eof, "Truncated \\uXXXX escape sequence.", .{});
            };
            const digit: u16 = switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => c - 'a' + 10,
                'A'...'F' => c - 'A' + 10,
                else => return self.failDetail(error.InvalidEscape, self.total_bytes, "4 hex digits", .string, "Invalid hex digit '{c}' in \\uXXXX escape.", .{c}),
            };
            value = (value << 4) | digit;
        }
        return value;
    }

    fn readEscapeSequence(self: *StreamParser) ParseError!struct { buf: [4]u8, len: u8 } {
        const esc_pos = self.total_bytes - 1;
        const c = try self.nextRaw() orelse {
            return self.failDetail(error.UnexpectedEof, esc_pos, "escape sequence", .eof, "Incomplete escape sequence.", .{});
        };
        var out: [4]u8 = undefined;
        switch (c) {
            '"' => {
                out[0] = '"';
                return .{ .buf = out, .len = 1 };
            },
            '\\' => {
                out[0] = '\\';
                return .{ .buf = out, .len = 1 };
            },
            '/' => {
                out[0] = '/';
                return .{ .buf = out, .len = 1 };
            },
            'b' => {
                out[0] = 0x08;
                return .{ .buf = out, .len = 1 };
            },
            'f' => {
                out[0] = 0x0C;
                return .{ .buf = out, .len = 1 };
            },
            'n' => {
                out[0] = '\n';
                return .{ .buf = out, .len = 1 };
            },
            'r' => {
                out[0] = '\r';
                return .{ .buf = out, .len = 1 };
            },
            't' => {
                out[0] = '\t';
                return .{ .buf = out, .len = 1 };
            },
            'u' => {
                const high = try self.readHex4();
                if (high >= 0xD800 and high <= 0xDBFF) {
                    const b1 = try self.nextRaw() orelse {
                        return self.failDetail(error.InvalidSurrogate, esc_pos, "low surrogate", .eof, "Unpaired high surrogate 0x{X:0>4}.", .{high});
                    };
                    const b2 = try self.nextRaw() orelse {
                        return self.failDetail(error.InvalidSurrogate, esc_pos, "low surrogate", .eof, "Unpaired high surrogate 0x{X:0>4}.", .{high});
                    };
                    if (b1 != '\\' or b2 != 'u') {
                        return self.failDetail(error.InvalidSurrogate, esc_pos, "low surrogate \\uDC00..\\uDFFF", .string, "Unpaired high surrogate 0x{X:0>4}.", .{high});
                    }
                    const low = try self.readHex4();
                    if (low < 0xDC00 or low > 0xDFFF) {
                        return self.failDetail(error.InvalidSurrogate, esc_pos, "low surrogate \\uDC00..\\uDFFF", .string, "Invalid low surrogate 0x{X:0>4}.", .{low});
                    }
                    const cp: u21 = 0x10000 + (@as(u21, high - 0xD800) << 10) + @as(u21, low - 0xDC00);
                    const len = std.unicode.utf8Encode(cp, &out) catch {
                        return self.fail(error.InvalidSurrogate, esc_pos, "valid Unicode scalar", .string);
                    };
                    return .{ .buf = out, .len = @intCast(len) };
                } else if (high >= 0xDC00 and high <= 0xDFFF) {
                    return self.failDetail(error.InvalidSurrogate, esc_pos, "valid Unicode scalar", .string, "Unexpected lone low surrogate 0x{X:0>4}.", .{high});
                } else {
                    const len = std.unicode.utf8Encode(@intCast(high), &out) catch {
                        return self.fail(error.InvalidSurrogate, esc_pos, "valid Unicode scalar", .string);
                    };
                    return .{ .buf = out, .len = @intCast(len) };
                }
            },
            else => |bad| {
                return self.failDetail(error.InvalidEscape, esc_pos, "valid escape sequence", .string, "Invalid escape character '\\{c}'.", .{bad});
            },
        }
    }

    /// Читает JSON-строку в `target_allocator` (всегда копирует, т.к. буфер потока перезаписывается).
    pub fn parseString(self: *StreamParser, target_allocator: Allocator, strategy: AllocationStrategy) ParseError![]const u8 {
        _ = strategy;
        const first = try self.peekRaw() orelse return self.fail(error.UnexpectedEof, self.total_bytes, "string", .eof);
        if (first != '"') return self.fail(error.TypeMismatch, self.total_bytes, "string", try self.peekKind());
        self.advanceRaw(first);

        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(target_allocator);

        while (true) {
            const b = try self.nextRaw() orelse {
                return self.failDetail(error.UnexpectedEof, self.total_bytes, "closing '\"'", .eof, "Unterminated string literal.", .{});
            };
            if (b == '"') {
                return try list.toOwnedSlice(target_allocator);
            } else if (b == '\\') {
                const decoded = try self.readEscapeSequence();
                try self.checkTokenLen(list.items.len, decoded.len);
                try list.appendSlice(target_allocator, decoded.buf[0..decoded.len]);
            } else if (b < 0x20) {
                return self.failDetail(error.SyntaxError, self.total_bytes - 1, "escaped character", .string, "Unescaped control character 0x{x:0>2} in string.", .{b});
            } else if (b >= 0x80) {
                const decoded = try self.readUtf8Seq(b);
                try self.checkTokenLen(list.items.len, decoded.len);
                try list.appendSlice(target_allocator, decoded.buf[0..decoded.len]);
            } else {
                try self.checkTokenLen(list.items.len, 1);
                try list.append(target_allocator, b);
            }
        }
    }

    /// Разбирает ключ объекта в `stack_buf` (при переполнении использует переиспользуемый `self.token_buf`).
    pub fn parseKeyTemp(self: *StreamParser, allocator: Allocator, stack_buf: []u8) ParseError!StringToken {
        _ = allocator;
        const first = try self.peekRaw() orelse return self.fail(error.UnexpectedEof, self.total_bytes, "string", .eof);
        if (first != '"') return self.fail(error.TypeMismatch, self.total_bytes, "string", try self.peekKind());
        self.advanceRaw(first);

        var stack_len: usize = 0;
        var using_token_buf = false;

        while (true) {
            const b = try self.nextRaw() orelse {
                return self.failDetail(error.UnexpectedEof, self.total_bytes, "closing '\"'", .eof, "Unterminated string literal.", .{});
            };
            if (b == '"') {
                if (using_token_buf) {
                    return .{ .slice = self.token_buf.items, .allocated = false };
                }
                return .{ .slice = stack_buf[0..stack_len], .allocated = false };
            } else if (b == '\\') {
                const decoded = try self.readEscapeSequence();
                const s = decoded.buf[0..decoded.len];
                if (!using_token_buf and stack_len + s.len <= stack_buf.len) {
                    @memcpy(stack_buf[stack_len..][0..s.len], s);
                    stack_len += s.len;
                } else {
                    if (!using_token_buf) {
                        self.token_buf.clearRetainingCapacity();
                        try self.token_buf.appendSlice(self.backing_allocator, stack_buf[0..stack_len]);
                        using_token_buf = true;
                    }
                    try self.checkTokenLen(self.token_buf.items.len, s.len);
                    try self.token_buf.appendSlice(self.backing_allocator, s);
                }
            } else if (b < 0x20) {
                return self.failDetail(error.SyntaxError, self.total_bytes - 1, "escaped character", .string, "Unescaped control character 0x{x:0>2} in string.", .{b});
            } else if (b >= 0x80) {
                const decoded = try self.readUtf8Seq(b);
                const s = decoded.buf[0..decoded.len];
                if (!using_token_buf and stack_len + s.len <= stack_buf.len) {
                    @memcpy(stack_buf[stack_len..][0..s.len], s);
                    stack_len += s.len;
                } else {
                    if (!using_token_buf) {
                        self.token_buf.clearRetainingCapacity();
                        try self.token_buf.appendSlice(self.backing_allocator, stack_buf[0..stack_len]);
                        using_token_buf = true;
                    }
                    try self.checkTokenLen(self.token_buf.items.len, s.len);
                    try self.token_buf.appendSlice(self.backing_allocator, s);
                }
            } else {
                if (!using_token_buf and stack_len < stack_buf.len) {
                    stack_buf[stack_len] = b;
                    stack_len += 1;
                } else {
                    if (!using_token_buf) {
                        self.token_buf.clearRetainingCapacity();
                        try self.token_buf.appendSlice(self.backing_allocator, stack_buf[0..stack_len]);
                        using_token_buf = true;
                    }
                    try self.checkTokenLen(self.token_buf.items.len, 1);
                    try self.token_buf.append(self.backing_allocator, b);
                }
            }
        }
    }

    /// Инкрементально сканирует и валидирует JSON-число в `self.token_buf`.
    /// Возвращённый `NumberToken.slice` действителен до следующего вызова `scanNumber` / `parseKeyTemp`.
    pub fn scanNumber(self: *StreamParser) ParseError!NumberToken {
        self.token_buf.clearRetainingCapacity();
        const start = self.total_bytes;

        var b = try self.peekRaw() orelse return self.fail(error.UnexpectedEof, start, "number", .eof);
        if (b == '-') {
            try self.token_buf.append(self.backing_allocator, b);
            self.advanceRaw(b);
            b = try self.peekRaw() orelse return self.failDetail(error.InvalidNumber, start, "number", .eof, "Expected digit after '-'.", .{});
        }

        if (b == '0') {
            try self.token_buf.append(self.backing_allocator, b);
            self.advanceRaw(b);
            if (try self.peekRaw()) |nb| {
                if (nb >= '0' and nb <= '9') {
                    return self.failDetail(error.InvalidNumber, start, "number", .number, "Leading zeros are not allowed in JSON numbers.", .{});
                }
            }
        } else if (b >= '1' and b <= '9') {
            try self.token_buf.append(self.backing_allocator, b);
            self.advanceRaw(b);
            while (try self.peekRaw()) |nb| {
                if (nb < '0' or nb > '9') break;
                try self.checkTokenLen(self.token_buf.items.len, 1);
                try self.token_buf.append(self.backing_allocator, nb);
                self.advanceRaw(nb);
            }
        } else {
            return self.failDetail(error.InvalidNumber, start, "number", .number, "Invalid JSON number syntax.", .{});
        }

        var is_float = false;

        if (try self.peekRaw()) |nb| {
            if (nb == '.') {
                is_float = true;
                try self.checkTokenLen(self.token_buf.items.len, 1);
                try self.token_buf.append(self.backing_allocator, nb);
                self.advanceRaw(nb);

                const d = try self.peekRaw() orelse return self.failDetail(error.InvalidNumber, self.total_bytes, "digit", .eof, "Expected digit after decimal point.", .{});
                if (d < '0' or d > '9') {
                    return self.failDetail(error.InvalidNumber, self.total_bytes, "digit", .number, "Expected digit after decimal point.", .{});
                }
                while (try self.peekRaw()) |fb| {
                    if (fb < '0' or fb > '9') break;
                    try self.checkTokenLen(self.token_buf.items.len, 1);
                    try self.token_buf.append(self.backing_allocator, fb);
                    self.advanceRaw(fb);
                }
            }
        }

        if (try self.peekRaw()) |nb| {
            if (nb == 'e' or nb == 'E') {
                is_float = true;
                try self.checkTokenLen(self.token_buf.items.len, 1);
                try self.token_buf.append(self.backing_allocator, nb);
                self.advanceRaw(nb);

                if (try self.peekRaw()) |sb| {
                    if (sb == '+' or sb == '-') {
                        try self.checkTokenLen(self.token_buf.items.len, 1);
                        try self.token_buf.append(self.backing_allocator, sb);
                        self.advanceRaw(sb);
                    }
                }
                const d = try self.peekRaw() orelse return self.failDetail(error.InvalidNumber, self.total_bytes, "digit", .eof, "Expected digit in exponent.", .{});
                if (d < '0' or d > '9') {
                    return self.failDetail(error.InvalidNumber, self.total_bytes, "digit", .number, "Expected digit in exponent.", .{});
                }
                while (try self.peekRaw()) |eb| {
                    if (eb < '0' or eb > '9') break;
                    try self.checkTokenLen(self.token_buf.items.len, 1);
                    try self.token_buf.append(self.backing_allocator, eb);
                    self.advanceRaw(eb);
                }
            }
        }

        if (try self.peekRaw()) |delim| {
            switch (delim) {
                ' ', '\t', '\n', '\r', ',', ']', '}' => {},
                '/' => if (!self.options.allow_comments) {
                    return self.failDetail(error.InvalidNumber, self.total_bytes, "delimiter", .number, "Unexpected character '/' in number.", .{});
                },
                else => return self.failDetail(error.InvalidNumber, self.total_bytes, "delimiter", .number, "Unexpected character '{c}' in number.", .{delim}),
            }
        }

        return .{
            .slice = self.token_buf.items,
            .is_float = is_float,
        };
    }

    /// Пропускает и валидирует следующее JSON-значение в потоке без его материализации.
    pub fn skipValue(self: *StreamParser) ParseError!void {
        const b = try self.peekByte() orelse return self.fail(error.UnexpectedEof, self.total_bytes, "JSON value", .eof);
        switch (b) {
            '{' => {
                try self.enterContainer();
                defer self.leaveContainer();
                self.advanceRaw(b);
                if ((try self.peekByte()) == '}') {
                    self.consumeByte();
                    return;
                }
                while (true) {
                    const nb = try self.peekByte() orelse return self.fail(error.UnexpectedEof, self.total_bytes, "object key", .eof);
                    if (nb != '"') return self.fail(error.SyntaxError, self.total_bytes, "object key string", try self.peekKind());
                    try self.skipString();
                    try self.expectColon();
                    try self.skipValue();
                    const sep = try self.peekByte() orelse return self.fail(error.UnexpectedEof, self.total_bytes, "',' or '}'", .eof);
                    if (sep == ',') {
                        self.consumeByte();
                        if (self.options.allow_trailing_commas and (try self.peekByte()) == '}') {
                            self.consumeByte();
                            return;
                        }
                        continue;
                    }
                    if (sep == '}') {
                        self.consumeByte();
                        return;
                    }
                    return self.fail(error.SyntaxError, self.total_bytes, "',' or '}'", .unknown);
                }
            },
            '[' => {
                try self.enterContainer();
                defer self.leaveContainer();
                self.advanceRaw(b);
                if ((try self.peekByte()) == ']') {
                    self.consumeByte();
                    return;
                }
                while (true) {
                    try self.skipValue();
                    const sep = try self.peekByte() orelse return self.fail(error.UnexpectedEof, self.total_bytes, "',' or ']'", .eof);
                    if (sep == ',') {
                        self.consumeByte();
                        if (self.options.allow_trailing_commas and (try self.peekByte()) == ']') {
                            self.consumeByte();
                            return;
                        }
                        continue;
                    }
                    if (sep == ']') {
                        self.consumeByte();
                        return;
                    }
                    return self.fail(error.SyntaxError, self.total_bytes, "',' or ']'", .unknown);
                }
            },
            '"' => try self.skipString(),
            't' => try self.expectLiteral("true"),
            'f' => try self.expectLiteral("false"),
            'n' => try self.expectLiteral("null"),
            '-', '0'...'9' => _ = try self.scanNumber(),
            else => return self.fail(error.SyntaxError, self.total_bytes, "JSON value", .unknown),
        }
    }

    fn skipString(self: *StreamParser) ParseError!void {
        const first = try self.peekRaw() orelse return self.fail(error.UnexpectedEof, self.total_bytes, "string", .eof);
        if (first != '"') return self.fail(error.SyntaxError, self.total_bytes, "string", try self.peekKind());
        self.advanceRaw(first);
        while (true) {
            const b = try self.nextRaw() orelse {
                return self.failDetail(error.UnexpectedEof, self.total_bytes, "closing '\"'", .eof, "Unterminated string literal.", .{});
            };
            if (b == '"') return;
            if (b == '\\') {
                _ = try self.readEscapeSequence();
            } else if (b < 0x20) {
                return self.failDetail(error.SyntaxError, self.total_bytes - 1, "escaped character", .string, "Unescaped control character 0x{x:0>2} in string.", .{b});
            } else if (b >= 0x80) {
                try self.validateUtf8Continuation(b);
            }
        }
    }
};

/// Инкрементально читает и десериализует одно значение `T` из `*std.Io.Reader`.
pub fn parseFromReader(
    comptime T: type,
    allocator: Allocator,
    reader: *Io.Reader,
    options: StreamOptions,
) StreamError!Parsed(T) {
    var sp = try StreamParser.init(allocator, reader, options);
    defer sp.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const value = reflection_mod.parseTyped(T, &sp, arena.allocator()) catch |err| {
        if (sp.readError()) |io_err| return io_err;
        return err;
    };
    sp.expectEnd() catch |err| {
        if (sp.readError()) |io_err| return io_err;
        return err;
    };
    return .{
        .arena = arena,
        .value = value,
    };
}

/// Инкрементально читает JSON из `*std.Io.Reader` в динамический `Document`.
pub fn parseValueFromReader(
    allocator: Allocator,
    reader: *Io.Reader,
    options: StreamOptions,
) StreamError!value_mod.Document {
    var sp = try StreamParser.init(allocator, reader, options);
    defer sp.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const root = value_mod.Value.parseValue(&sp, arena.allocator()) catch |err| {
        if (sp.readError()) |io_err| return io_err;
        return err;
    };
    sp.expectEnd() catch |err| {
        if (sp.readError()) |io_err| return io_err;
        return err;
    };
    return .{
        .arena = arena,
        .root = root,
    };
}

/// Потоковый итератор элементов большого JSON-массива с ограниченным потреблением памяти
/// (не зависит от общего размера потока; определяется `buffer_size` и размером крупнейшего элемента/токена).
///
/// Разделяет память парсера (фиксированный буфер чтения + рабочий буфер токенов)
/// и память текущего элемента (`item_arena`), которая сбрасывается через `.retain_capacity`
/// на каждом вызове `next()`.
///
/// Пример:
/// ```zig
/// var iter = try json.iterate(User, allocator, &reader);
/// defer iter.deinit();
///
/// while (try iter.next()) |user| {
///     // user действителен до следующего вызова next() или deinit().
///     std.debug.print("{s}\n", .{user.name});
/// }
/// ```
pub fn ArrayIterator(comptime T: type) type {
    return struct {
        const Self = @This();

        sp: StreamParser,
        item_arena: std.heap.ArenaAllocator,
        first: bool = true,
        finished: bool = false,
        index: usize = 0,

        /// Создаёт итератор и проверяет открывающую скобку `[`.
        pub fn init(
            backing_allocator: Allocator,
            reader: *Io.Reader,
            options: StreamOptions,
        ) StreamError!Self {
            var sp = try StreamParser.init(backing_allocator, reader, options);
            errdefer sp.deinit();

            const b = sp.peekByte() catch |err| {
                if (sp.readError()) |io_err| return io_err;
                return err;
            } orelse return sp.fail(error.UnexpectedEof, sp.currentOffset(), "array", .eof);
            if (b != '[') {
                return sp.fail(error.TypeMismatch, sp.currentOffset(), "array", try sp.peekKind());
            }
            try sp.enterContainer();
            sp.consumeByte(); // '['

            return .{
                .sp = sp,
                .item_arena = std.heap.ArenaAllocator.init(backing_allocator),
            };
        }

        /// Освобождает буферы парсера и арену текущего элемента.
        pub fn deinit(self: *Self) void {
            self.item_arena.deinit();
            self.sp.deinit();
            self.* = undefined;
        }

        /// Подготавливает поток к следующему элементу и возвращает `false`, если массив завершён.
        fn beginNextItem(self: *Self) StreamError!bool {
            if (self.finished) return false;
            if (self.first) {
                self.first = false;
                const b = self.sp.peekByte() catch |err| {
                    if (self.sp.readError()) |io_err| return io_err;
                    return err;
                } orelse return self.sp.fail(error.UnexpectedEof, self.sp.currentOffset(), "']' or element", .eof);
                if (b == ']') {
                    self.sp.consumeByte();
                    self.sp.leaveContainer();
                    self.finished = true;
                    self.sp.expectEnd() catch |err| {
                        if (self.sp.readError()) |io_err| return io_err;
                        return err;
                    };
                    return false;
                }
                return true;
            }

            const sep = self.sp.peekByte() catch |err| {
                if (self.sp.readError()) |io_err| return io_err;
                return err;
            } orelse return self.sp.fail(error.UnexpectedEof, self.sp.currentOffset(), "',' or ']'", .eof);

            if (sep == ',') {
                self.sp.consumeByte();
                if (self.sp.options.allow_trailing_commas) {
                    const nb = self.sp.peekByte() catch |err| {
                        if (self.sp.readError()) |io_err| return io_err;
                        return err;
                    } orelse return self.sp.fail(error.UnexpectedEof, self.sp.currentOffset(), "']' or element", .eof);
                    if (nb == ']') {
                        self.sp.consumeByte();
                        self.sp.leaveContainer();
                        self.finished = true;
                        self.sp.expectEnd() catch |err| {
                            if (self.sp.readError()) |io_err| return io_err;
                            return err;
                        };
                        return false;
                    }
                }
                return true;
            }
            if (sep == ']') {
                self.sp.consumeByte();
                self.sp.leaveContainer();
                self.finished = true;
                self.sp.expectEnd() catch |err| {
                    if (self.sp.readError()) |io_err| return io_err;
                    return err;
                };
                return false;
            }
            return self.sp.fail(error.SyntaxError, self.sp.currentOffset(), "',' or ']'", .unknown);
        }

        /// Возвращает следующий элемент массива либо `null` по достижении `]`.
        ///
        /// ВНИМАНИЕ: возвращённое значение (и все строки/срезы внутри него) действительно
        /// только до следующего вызова `next()` или `deinit()`. Чтобы сохранить элемент надолго,
        /// используйте `nextOwned(allocator)` или `detach(allocator, elem)`.
        pub fn next(self: *Self) StreamError!?T {
            _ = self.item_arena.reset(.retain_capacity);
            if (!(try self.beginNextItem())) return null;

            self.sp.pushIndex(self.index);
            defer self.sp.popPath();
            const val = reflection_mod.parseTyped(T, &self.sp, self.item_arena.allocator()) catch |err| {
                if (self.sp.readError()) |io_err| return io_err;
                return err;
            };
            self.index += 1;
            return val;
        }

        /// Возвращает следующий элемент в независимом `Parsed(T)` (переживает `iter.deinit()`).
        pub fn nextOwned(self: *Self, allocator: Allocator) StreamError!?Parsed(T) {
            if (!(try self.beginNextItem())) return null;

            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();

            self.sp.pushIndex(self.index);
            defer self.sp.popPath();
            const val = reflection_mod.parseTyped(T, &self.sp, arena.allocator()) catch |err| {
                if (self.sp.readError()) |io_err| return io_err;
                return err;
            };
            self.index += 1;
            return .{
                .arena = arena,
                .value = val,
            };
        }

        /// Клонирует элемент, полученный из `next()`, в независимый `Parsed(T)`.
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
