//! Динамическое представление JSON (`Value`) и владеющий контейнер `Document` с inline `ArenaAllocator`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const options_mod = @import("options.zig");
const diag_mod = @import("diagnostics.zig");
const parser_mod = @import("parser.zig");
const path_mod = @import("path.zig");
const pointer_mod = @import("pointer.zig");
const serializer_mod = @import("serializer.zig");
const reflection_mod = @import("reflection.zig");

/// Неуправляемый динамический массив JSON-значений.
pub const Array = std.ArrayList(Value);
/// Неуправляемая упорядоченная хеш-таблица ключей и JSON-значений (сохраняет порядок вставки).
pub const Object = std.StringArrayHashMapUnmanaged(Value);

pub const ParseOptions = options_mod.ParseOptions;
pub const StringifyOptions = options_mod.StringifyOptions;
pub const MergeOptions = options_mod.MergeOptions;
pub const ParseError = diag_mod.ParseError;
pub const StringifyError = diag_mod.StringifyError;
pub const PathError = diag_mod.PathError;
pub const PointerError = diag_mod.PointerError;
pub const PatchError = diag_mod.PatchError;
pub const PatchDiagnostics = diag_mod.PatchDiagnostics;
pub const ValueKind = diag_mod.ValueKind;
pub const Parser = parser_mod.Parser;
pub const PathIterator = path_mod.PathIterator;

/// Набор ошибок при типизированном чтении из `Value` и `Document`.
pub const AccessError = PathError || error{ TypeMismatch, Overflow, InvalidNumber };

/// Набор ошибок при изменении `Value` / `Document` и конвертации значений Zig в `Value`.
pub const MutateError = PathError || error{ InvalidFloat, OutOfMemory };

/// Вспомогательный флаг, указывающий, кто управляет памятью `Value` при мутациях.
const Ownership = enum {
    /// Самостоятельное значение на GPA: при замене старых значений вызывается `deinit`.
    standalone,
    /// Значение внутри `ArenaAllocator` (`Document`): за освобождение отвечает арена,
    /// поэтому `free` для отдельных поддеревьев/строк (включая заимствованные в zero-copy) не вызывается.
    arena_backed,
};

/// Тег типа динамического JSON-значения `Value`.
pub const ValueType = enum {
    null,
    bool,
    integer,
    float,
    number_string,
    string,
    array,
    object,

    /// Возвращает строковое имя типа для сообщений и отладки.
    pub fn name(self: ValueType) []const u8 {
        return switch (self) {
            .null => "null",
            .bool => "bool",
            .integer => "integer",
            .float => "float",
            .number_string => "number",
            .string => "string",
            .array => "array",
            .object => "object",
        };
    }

    /// Преобразует `ValueType` в `ValueKind` для `Diagnostics`.
    pub fn toValueKind(self: ValueType) ValueKind {
        return switch (self) {
            .null => .null,
            .bool => .bool,
            .integer => .integer,
            .float => .float,
            .number_string => .number,
            .string => .string,
            .array => .array,
            .object => .object,
        };
    }
};

/// Динамическое представление любого JSON-значения.
///
/// При создании через `parseValue` или `Document` вся память принадлежит встроенной арене
/// `Document` и освобождается одним вызовом `doc.deinit()`.
/// Самостоятельные значения, созданные напрямую на обычном аллокаторе с копированием строк,
/// освобождаются через `value.deinit(allocator)`.
/// НЕ вызывайте `Value.deinit()` для значений с заимствованными строками (`AllocationStrategy.borrow_strings`)
/// или принадлежащих `Document`.
pub const Value = union(ValueType) {
    null,
    bool: bool,
    integer: i64,
    float: f64,
    number_string: []const u8,
    string: []const u8,
    array: Array,
    object: Object,

    /// Пустой JSON-объект `{}`.
    pub const empty_object: Value = .{ .object = .empty };
    /// Пустой JSON-массив `[]`.
    pub const empty_array: Value = .{ .array = .empty };

    /// Рекурсивно освобождает память самостоятельного `Value`, выделенного на обычном аллокаторе.
    ///
    /// Нельзя вызывать для значений с `.borrow_strings` (строки заимствованы из внешнего буфера).
    pub fn deinit(self: *Value, allocator: Allocator) void {
        switch (self.*) {
            .null, .bool, .integer, .float => {},
            .number_string => |s| allocator.free(s),
            .string => |s| allocator.free(s),
            .array => |*arr| {
                for (arr.items) |*item| {
                    item.deinit(allocator);
                }
                arr.deinit(allocator);
            },
            .object => |*obj| {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    entry.value_ptr.deinit(allocator);
                }
                obj.deinit(allocator);
            },
        }
        self.* = .null;
    }

    // -------------------------------------------------------------------------
    // Проверка типа и размера
    // -------------------------------------------------------------------------

    /// Возвращает активный тег `ValueType`.
    pub inline fn getType(self: Value) ValueType {
        return std.meta.activeTag(self);
    }

    /// Проверяет, равно ли значение `null`.
    pub inline fn isNull(self: Value) bool {
        return self == .null;
    }

    /// Проверяет, является ли значение логическим типом.
    pub inline fn isBool(self: Value) bool {
        return self == .bool;
    }

    /// Проверяет, хранится ли значение как точное целое `i64`.
    pub inline fn isInt(self: Value) bool {
        return self == .integer;
    }

    /// Проверяет, хранится ли значение как `f64`.
    pub inline fn isFloat(self: Value) bool {
        return self == .float;
    }

    /// Проверяет, является ли значение любым JSON-числом (`integer`, `float` или `number_string`).
    pub inline fn isNumber(self: Value) bool {
        return switch (self) {
            .integer, .float, .number_string => true,
            else => false,
        };
    }

    /// Проверяет, является ли значение строкой.
    pub inline fn isString(self: Value) bool {
        return self == .string;
    }

    /// Проверяет, является ли значение массивом.
    pub inline fn isArray(self: Value) bool {
        return self == .array;
    }

    /// Проверяет, является ли значение объектом.
    pub inline fn isObject(self: Value) bool {
        return self == .object;
    }

    /// Возвращает число элементов массива, пар в объекте или байт в строке (`0` для скаляров).
    pub fn len(self: Value) usize {
        return switch (self) {
            .array => |a| a.items.len,
            .object => |o| o.count(),
            .string => |s| s.len,
            else => 0,
        };
    }

    /// Возвращает `true`, если `len() == 0`.
    pub inline fn isEmpty(self: Value) bool {
        return self.len() == 0;
    }

    // -------------------------------------------------------------------------
    // Парсинг в Value (обобщённый для *Parser и *StreamParser)
    // -------------------------------------------------------------------------

    /// Разбирает одно JSON-значение из `parser` (`*Parser` или `*StreamParser`) в `allocator`.
    ///
    /// Рекомендуется передавать аллокатор арены. При `options.allocation == .borrow_strings`
    /// и ошибке парсинга отдельные заимствованные строки не освобождаются (избегает UB/invalid free).
    pub fn parseValue(parser: anytype, allocator: Allocator) ParseError!Value {
        const b = try parser.peekByte() orelse {
            return parser.fail(error.UnexpectedEof, parser.currentOffset(), "JSON value", .eof);
        };
        return switch (b) {
            '{' => try parseObject(parser, allocator),
            '[' => try parseArray(parser, allocator),
            '"' => .{ .string = try parser.parseString(allocator, parser.options.allocation) },
            't' => {
                try parser.expectLiteral("true");
                return .{ .bool = true };
            },
            'f' => {
                try parser.expectLiteral("false");
                return .{ .bool = false };
            },
            'n' => {
                try parser.expectLiteral("null");
                return .null;
            },
            '-', '0'...'9' => {
                const tok = try parser.scanNumber();
                if (!parser.options.parse_numbers) {
                    const s = if (parser.options.allocation == .copy_strings)
                        try allocator.dupe(u8, tok.slice)
                    else
                        tok.slice;
                    return .{ .number_string = s };
                }
                return try valueFromNumberToken(allocator, tok, parser.options.allocation);
            },
            else => return parser.fail(error.SyntaxError, parser.currentOffset(), "JSON value", .unknown),
        };
    }

    fn valueFromNumberToken(
        allocator: Allocator,
        tok: parser_mod.NumberToken,
        strategy: options_mod.AllocationStrategy,
    ) Allocator.Error!Value {
        if (!tok.is_float) {
            if (tok.slice.len == 2 and tok.slice[0] == '-' and tok.slice[1] == '0') {
                return .{ .integer = 0 };
            }
            if (std.fmt.parseInt(i64, tok.slice, 10)) |i| {
                return .{ .integer = i };
            } else |_| {
                const s = if (strategy == .copy_strings) try allocator.dupe(u8, tok.slice) else tok.slice;
                return .{ .number_string = s };
            }
        }
        const f = std.fmt.parseFloat(f64, tok.slice) catch {
            const s = if (strategy == .copy_strings) try allocator.dupe(u8, tok.slice) else tok.slice;
            return .{ .number_string = s };
        };
        if (std.math.isFinite(f)) {
            return .{ .float = f };
        }
        const s = if (strategy == .copy_strings) try allocator.dupe(u8, tok.slice) else tok.slice;
        return .{ .number_string = s };
    }

    fn parseArray(parser: anytype, allocator: Allocator) ParseError!Value {
        const owns_strings = parser.options.allocation == .copy_strings;
        try parser.enterContainer();
        defer parser.leaveContainer();
        parser.consumeByte(); // '['

        var arr: Array = .empty;
        errdefer {
            if (owns_strings) {
                for (arr.items) |*item| item.deinit(allocator);
            }
            arr.deinit(allocator);
        }

        if ((try parser.peekByte()) == ']') {
            parser.consumeByte();
            return .{ .array = arr };
        }

        var idx: usize = 0;
        while (true) {
            {
                parser.pushIndex(idx);
                defer parser.popPath();

                var elem = try parseValue(parser, allocator);
                errdefer if (owns_strings) elem.deinit(allocator);
                try arr.append(allocator, elem);
            }
            idx += 1;

            const sep = try parser.peekByte() orelse {
                return parser.fail(error.UnexpectedEof, parser.currentOffset(), "',' or ']'", .eof);
            };
            if (sep == ',') {
                parser.consumeByte();
                if (parser.options.allow_trailing_commas and (try parser.peekByte()) == ']') {
                    parser.consumeByte();
                    return .{ .array = arr };
                }
                continue;
            }
            if (sep == ']') {
                parser.consumeByte();
                return .{ .array = arr };
            }
            return parser.fail(error.SyntaxError, parser.currentOffset(), "',' or ']'", .unknown);
        }
    }

    fn parseObject(parser: anytype, allocator: Allocator) ParseError!Value {
        const owns_strings = parser.options.allocation == .copy_strings;
        try parser.enterContainer();
        defer parser.leaveContainer();
        parser.consumeByte(); // '{'

        var obj: Object = .empty;
        errdefer {
            if (owns_strings) {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    allocator.free(entry.key_ptr.*);
                    entry.value_ptr.deinit(allocator);
                }
            }
            obj.deinit(allocator);
        }

        if ((try parser.peekByte()) == '}') {
            parser.consumeByte();
            return .{ .object = obj };
        }

        while (true) {
            const key_start = parser.currentOffset();
            const nb = try parser.peekByte() orelse {
                return parser.fail(error.UnexpectedEof, parser.currentOffset(), "object key", .eof);
            };
            if (nb != '"') {
                return parser.fail(error.SyntaxError, parser.currentOffset(), "object key string", try parser.peekKind());
            }

            {
                const key_slice = try parser.parseString(allocator, parser.options.allocation);
                errdefer if (owns_strings) allocator.free(key_slice);

                try parser.expectColon();

                parser.pushKey(key_slice);
                defer parser.popPath();

                var val = try parseValue(parser, allocator);
                errdefer if (owns_strings) val.deinit(allocator);

                const gop = try obj.getOrPut(allocator, key_slice);
                if (gop.found_existing) {
                    switch (parser.options.duplicate_keys) {
                        .@"error" => {
                            return parser.failDetail(error.DuplicateKey, key_start, null, .object, "Duplicate object key '{s}'.", .{key_slice});
                        },
                        .use_first => {
                            if (owns_strings) {
                                allocator.free(key_slice);
                                val.deinit(allocator);
                            }
                        },
                        .use_last => {
                            if (owns_strings) {
                                allocator.free(key_slice);
                                gop.value_ptr.deinit(allocator);
                            }
                            gop.value_ptr.* = val;
                        },
                    }
                } else {
                    gop.value_ptr.* = val;
                }
            }

            const sep = try parser.peekByte() orelse {
                return parser.fail(error.UnexpectedEof, parser.currentOffset(), "',' or '}'", .eof);
            };
            if (sep == ',') {
                parser.consumeByte();
                if (parser.options.allow_trailing_commas and (try parser.peekByte()) == '}') {
                    parser.consumeByte();
                    return .{ .object = obj };
                }
                continue;
            }
            if (sep == '}') {
                parser.consumeByte();
                return .{ .object = obj };
            }
            return parser.fail(error.SyntaxError, parser.currentOffset(), "',' or '}'", .unknown);
        }
    }

    // -------------------------------------------------------------------------
    // Поиск и итерация
    // -------------------------------------------------------------------------

    /// Возвращает значение по ключу объекта либо `null`, если значение не объект или ключ отсутствует.
    pub fn get(self: Value, key: []const u8) ?Value {
        return switch (self) {
            .object => |obj| obj.get(key),
            else => null,
        };
    }

    /// Возвращает изменяемый указатель на значение по ключу объекта либо `null`.
    pub fn getPtr(self: *Value, key: []const u8) ?*Value {
        return switch (self.*) {
            .object => |*obj| obj.getPtr(key),
            else => null,
        };
    }

    /// Возвращает элемент массива по индексу `index` либо `null`.
    pub fn at(self: Value, index: usize) ?Value {
        return switch (self) {
            .array => |arr| if (index < arr.items.len) arr.items[index] else null,
            else => null,
        };
    }

    /// Возвращает изменяемый указатель на элемент массива по индексу `index` либо `null`.
    pub fn atPtr(self: *Value, index: usize) ?*Value {
        return switch (self.*) {
            .array => |*arr| if (index < arr.items.len) &arr.items[index] else null,
            else => null,
        };
    }

    /// Проверяет, содержит ли объект ключ `key`.
    pub fn has(self: Value, key: []const u8) bool {
        return switch (self) {
            .object => |obj| obj.contains(key),
            else => false,
        };
    }

    /// Возвращает срез элементов массива или `error.NotAnArray`.
    pub fn arrayItems(self: Value) AccessError![]const Value {
        return switch (self) {
            .array => |arr| arr.items,
            else => error.NotAnArray,
        };
    }

    /// Возвращает итератор по парам ключ/значение объекта или `error.NotAnObject`.
    pub fn objectIterator(self: *const Value) AccessError!Object.Iterator {
        return switch (self.*) {
            .object => |*obj| obj.iterator(),
            else => error.NotAnObject,
        };
    }

    // -------------------------------------------------------------------------
    // Типизированное чтение (включая единый API `as`, `getAs`, `getOr`, `getPathAs`, `getPathOr`)
    // -------------------------------------------------------------------------

    /// Приводит текущее `Value` к скалярному типу Zig (`bool`, целые, float, `[]const u8`, `enum`, `?T`, `Value`).
    ///
    /// Для сложных структур и коллекций используйте `json.fromValue`.
    pub fn as(self: Value, comptime T: type) AccessError!T {
        if (T == Value) return self;
        if (T == []const u8) return self.asString();
        return switch (@typeInfo(T)) {
            .bool => self.asBool(),
            .int, .comptime_int => self.asInt(T),
            .float, .comptime_float => self.asFloat(T),
            .optional => |opt| switch (self) {
                .null => null,
                else => try self.as(opt.child),
            },
            .@"enum" => |e| switch (self) {
                .string => |s| std.meta.stringToEnum(T, s) orelse error.TypeMismatch,
                .integer, .float, .number_string => blk: {
                    const n = self.asInt(e.tag_type) catch break :blk error.TypeMismatch;
                    if (e.mode == .nonexhaustive) break :blk @fromBackingInt(n);
                    break :blk std.enums.fromInt(T, n) orelse error.TypeMismatch;
                },
                else => error.TypeMismatch,
            },
            else => @compileError("Value.as does not support '" ++ @typeName(T) ++ "'; use json.fromValue instead."),
        };
    }

    /// Извлекает значение `key` из объекта и приводит его к типу `T`.
    pub fn getAs(self: Value, comptime T: type, key: []const u8) AccessError!T {
        return (try self.requireKey(key)).as(T);
    }

    /// Извлекает значение `key` из объекта как `T`; при **отсутствии ключа** возвращает `fallback`.
    ///
    /// Ошибки типов (`TypeMismatch`), переполнения (`Overflow`), некорректного числа (`InvalidNumber`)
    /// и не-объекта (`NotAnObject`) НЕ скрываются и всегда возвращаются вызывающему коду.
    pub fn getOr(self: Value, comptime T: type, key: []const u8, fallback: T) AccessError!T {
        const obj = switch (self) {
            .object => |o| o,
            else => return error.NotAnObject,
        };
        const val = obj.get(key) orelse return fallback;
        return val.as(T);
    }

    /// Преобразует `Value` в `bool`.
    pub fn asBool(self: Value) AccessError!bool {
        return switch (self) {
            .bool => |b| b,
            else => error.TypeMismatch,
        };
    }

    /// Преобразует `Value` в строковый срез (заимствуется из владельца `Value`).
    pub fn asString(self: Value) AccessError![]const u8 {
        return switch (self) {
            .string => |s| s,
            else => error.TypeMismatch,
        };
    }

    /// Преобразует числовое `Value` в точное целое типа `T` с проверкой переполнения и дробной части.
    pub fn asInt(self: Value, comptime T: type) AccessError!T {
        return switch (self) {
            .integer => |i| std.math.cast(T, i) orelse error.Overflow,
            .float => |f| floatToIntExact(T, f),
            .number_string => |s| parser_mod.decimalSliceToInt(T, s) catch |err| switch (err) {
                error.Overflow => error.Overflow,
                error.TypeMismatch => error.TypeMismatch,
                else => error.InvalidNumber,
            },
            else => error.TypeMismatch,
        };
    }

    /// Преобразует числовое `Value` в число с плавающей точкой `T`, отклоняя `±Infinity`.
    pub fn asFloat(self: Value, comptime T: type) AccessError!T {
        return switch (self) {
            .float => |f| {
                const v: T = @floatCast(f);
                if (!std.math.isFinite(v)) return error.Overflow;
                return v;
            },
            .integer => |i| {
                const v: T = @floatFromInt(i);
                if (!std.math.isFinite(v)) return error.Overflow;
                return v;
            },
            .number_string => |s| {
                const v = std.fmt.parseFloat(T, s) catch return error.InvalidNumber;
                if (!std.math.isFinite(v)) return error.Overflow;
                return v;
            },
            else => error.TypeMismatch,
        };
    }

    /// Возвращает `Array`, если значение является массивом.
    pub fn asArray(self: Value) AccessError!Array {
        return switch (self) {
            .array => |a| a,
            else => error.TypeMismatch,
        };
    }

    /// Возвращает `Object`, если значение является объектом.
    pub fn asObject(self: Value) AccessError!Object {
        return switch (self) {
            .object => |o| o,
            else => error.TypeMismatch,
        };
    }

    fn requireKey(self: Value, key: []const u8) AccessError!Value {
        const obj = switch (self) {
            .object => |o| o,
            else => return error.NotAnObject,
        };
        return obj.get(key) orelse error.KeyNotFound;
    }

    /// Возвращает строковое значение поля `key`.
    pub fn getString(self: Value, key: []const u8) AccessError![]const u8 {
        return (try self.requireKey(key)).asString();
    }

    /// Возвращает целочисленное значение поля `key` с проверкой переполнения.
    pub fn getInt(self: Value, comptime T: type, key: []const u8) AccessError!T {
        return (try self.requireKey(key)).asInt(T);
    }

    /// Возвращает число с плавающей точкой из поля `key`.
    pub fn getFloat(self: Value, comptime T: type, key: []const u8) AccessError!T {
        return (try self.requireKey(key)).asFloat(T);
    }

    /// Возвращает логическое значение поля `key`.
    pub fn getBool(self: Value, key: []const u8) AccessError!bool {
        return (try self.requireKey(key)).asBool();
    }

    /// Возвращает массив из поля `key`.
    pub fn getArray(self: Value, key: []const u8) AccessError!Array {
        return (try self.requireKey(key)).asArray();
    }

    /// Возвращает объект из поля `key`.
    pub fn getObject(self: Value, key: []const u8) AccessError!Object {
        return (try self.requireKey(key)).asObject();
    }

    /// Упрощённый помощник: возвращает строку поля `key` либо `fallback` при отсутствии ключа или несовпадении типа.
    /// Для строгого варианта, не скрывающего ошибки типов, используйте `getOr([]const u8, key, fallback)`.
    pub fn getStringOr(self: Value, key: []const u8, fallback: []const u8) []const u8 {
        return self.getString(key) catch fallback;
    }

    /// Упрощённый помощник: возвращает целое поля `key` либо `fallback` при любой ошибке доступа/типа.
    /// Для строгого варианта используйте `getOr(T, key, fallback)`.
    pub fn getIntOr(self: Value, comptime T: type, key: []const u8, fallback: T) T {
        return self.getInt(T, key) catch fallback;
    }

    /// Упрощённый помощник: возвращает float поля `key` либо `fallback` при любой ошибке доступа/типа.
    /// Для строгого варианта используйте `getOr(T, key, fallback)`.
    pub fn getFloatOr(self: Value, comptime T: type, key: []const u8, fallback: T) T {
        return self.getFloat(T, key) catch fallback;
    }

    /// Упрощённый помощник: возвращает bool поля `key` либо `fallback` при любой ошибке доступа/типа.
    /// Для строгого варианта используйте `getOr(bool, key, fallback)`.
    pub fn getBoolOr(self: Value, key: []const u8, fallback: bool) bool {
        return self.getBool(key) catch fallback;
    }

    // -------------------------------------------------------------------------
    // Конвертация из Zig и изменение
    // -------------------------------------------------------------------------

    /// Преобразует любое поддерживаемое значение Zig в глубоко владеемое `Value` в `allocator`.
    ///
    /// Все строки и ключи копируются, поэтому исходные буферы можно освобождать сразу.
    pub fn fromZig(allocator: Allocator, v: anytype) MutateError!Value {
        const T = @TypeOf(v);
        if (T == Value) {
            return try v.clone(allocator);
        }
        if (T == Document) {
            return try v.root.clone(allocator);
        }
        switch (@typeInfo(T)) {
            .null, .void => return .null,
            .bool => return .{ .bool = v },
            .comptime_int, .int => {
                if (std.math.cast(i64, v)) |i| {
                    return .{ .integer = i };
                }
                return .{ .number_string = try std.fmt.allocPrint(allocator, "{d}", .{v}) };
            },
            .float, .comptime_float => {
                const f: f64 = @floatCast(v);
                if (!std.math.isFinite(f)) return error.InvalidFloat;
                return .{ .float = f };
            },
            .optional => {
                if (v) |payload| {
                    return try fromZig(allocator, payload);
                }
                return .null;
            },
            .@"enum" => |e| {
                if (e.mode == .nonexhaustive) {
                    inline for (e.field_names) |fname| {
                        if (v == @field(T, fname)) {
                            return .{ .string = try allocator.dupe(u8, fname) };
                        }
                    }
                    return try fromZig(allocator, @backingInt(v));
                }
                return .{ .string = try allocator.dupe(u8, @tagName(v)) };
            },
            .enum_literal => return .{ .string = try allocator.dupe(u8, @tagName(v)) },
            .pointer => |ptr| switch (ptr.size) {
                .one => switch (@typeInfo(ptr.child)) {
                    .array => {
                        const Slice = []const std.meta.Elem(ptr.child);
                        return try fromZig(allocator, @as(Slice, v));
                    },
                    else => return try fromZig(allocator, v.*),
                },
                .slice => {
                    if (ptr.child == u8) {
                        return .{ .string = try allocator.dupe(u8, v) };
                    }
                    var arr: Array = .empty;
                    errdefer {
                        for (arr.items) |*item| item.deinit(allocator);
                        arr.deinit(allocator);
                    }
                    try arr.ensureTotalCapacity(allocator, v.len);
                    for (v) |item| {
                        var child = try fromZig(allocator, item);
                        errdefer child.deinit(allocator);
                        arr.appendAssumeCapacity(child);
                    }
                    return .{ .array = arr };
                },
                .many => {
                    if (ptr.sentinel() != null and ptr.child == u8) {
                        return .{ .string = try allocator.dupe(u8, std.mem.span(v)) };
                    }
                    @compileError("Cannot convert non-sentinel many-pointer '" ++ @typeName(T) ++ "' to json.Value");
                },
                else => @compileError("Cannot convert pointer type '" ++ @typeName(T) ++ "' to json.Value"),
            },
            .array => |arr_info| {
                if (arr_info.child == u8) {
                    return .{ .string = try allocator.dupe(u8, &v) };
                }
                var arr: Array = .empty;
                errdefer {
                    for (arr.items) |*item| item.deinit(allocator);
                    arr.deinit(allocator);
                }
                try arr.ensureTotalCapacity(allocator, arr_info.len);
                for (v) |item| {
                    var child = try fromZig(allocator, item);
                    errdefer child.deinit(allocator);
                    arr.appendAssumeCapacity(child);
                }
                return .{ .array = arr };
            },
            .vector => |vec_info| {
                const as_array: [vec_info.len]vec_info.child = v;
                return try fromZig(allocator, as_array);
            },
            .@"union" => |u| {
                if (u.tag_type == null) {
                    @compileError("Cannot convert untagged union '" ++ @typeName(T) ++ "' to json.Value");
                }
                var obj: Object = .empty;
                errdefer {
                    var it = obj.iterator();
                    while (it.next()) |e| {
                        allocator.free(e.key_ptr.*);
                        e.value_ptr.deinit(allocator);
                    }
                    obj.deinit(allocator);
                }
                const Tag = u.tag_type.?;
                inline for (u.field_names, u.field_types) |fname, ftype| {
                    if (v == @field(Tag, fname)) {
                        const k = try allocator.dupe(u8, fname);
                        errdefer allocator.free(k);
                        var payload = if (ftype == void) Value.empty_object else try fromZig(allocator, @field(v, fname));
                        errdefer payload.deinit(allocator);
                        try obj.put(allocator, k, payload);
                        break;
                    }
                }
                return .{ .object = obj };
            },
            .@"struct" => |s| {
                if (comptime reflection_mod.arrayListElementType(T) != null or reflection_mod.managedArrayListElementType(T) != null) {
                    return try fromZig(allocator, v.items);
                }
                if (comptime reflection_mod.stringMapValueType(T) != null or reflection_mod.managedStringMapValueType(T) != null) {
                    var obj: Object = .empty;
                    errdefer {
                        var it = obj.iterator();
                        while (it.next()) |e| {
                            allocator.free(e.key_ptr.*);
                            e.value_ptr.deinit(allocator);
                        }
                        obj.deinit(allocator);
                    }
                    var mit = v.iterator();
                    while (mit.next()) |entry| {
                        const k = try allocator.dupe(u8, entry.key_ptr.*);
                        errdefer allocator.free(k);
                        var val = try fromZig(allocator, entry.value_ptr.*);
                        errdefer val.deinit(allocator);
                        try obj.put(allocator, k, val);
                    }
                    return .{ .object = obj };
                }
                if (s.is_tuple) {
                    var arr: Array = .empty;
                    errdefer {
                        for (arr.items) |*item| item.deinit(allocator);
                        arr.deinit(allocator);
                    }
                    try arr.ensureTotalCapacity(allocator, s.field_names.len);
                    inline for (s.field_names) |fname| {
                        var child = try fromZig(allocator, @field(v, fname));
                        errdefer child.deinit(allocator);
                        arr.appendAssumeCapacity(child);
                    }
                    return .{ .array = arr };
                }
                var obj: Object = .empty;
                errdefer {
                    var it = obj.iterator();
                    while (it.next()) |e| {
                        allocator.free(e.key_ptr.*);
                        e.value_ptr.deinit(allocator);
                    }
                    obj.deinit(allocator);
                }
                inline for (s.field_names, s.field_types) |fname, ftype| {
                    if (ftype == void) continue;
                    const meta = comptime reflection_mod.getFieldMeta(T, fname, .original);
                    if (meta.skip or meta.skip_serialize) continue;
                    const k = try allocator.dupe(u8, meta.json_name);
                    errdefer allocator.free(k);
                    var child = try fromZig(allocator, @field(v, fname));
                    errdefer child.deinit(allocator);
                    try obj.put(allocator, k, child);
                }
                return .{ .object = obj };
            },
            else => @compileError("Cannot convert unsupported type '" ++ @typeName(T) ++ "' to json.Value"),
        }
    }

    /// Устанавливает поле `key` объекта в значение `value` (для самостоятельного `Value` на GPA).
    pub fn put(self: *Value, allocator: Allocator, key: []const u8, value: anytype) MutateError!void {
        return self.putWithOwnership(allocator, key, value, .standalone);
    }

    fn putWithOwnership(self: *Value, allocator: Allocator, key: []const u8, value: anytype, ownership: Ownership) MutateError!void {
        if (self.* != .object) return error.NotAnObject;
        var converted = try fromZig(allocator, value);
        errdefer if (ownership == .standalone) converted.deinit(allocator);

        if (self.object.getPtr(key)) |existing| {
            if (ownership == .standalone) existing.deinit(allocator);
            existing.* = converted;
            return;
        }
        const key_copy = try allocator.dupe(u8, key);
        errdefer if (ownership == .standalone) allocator.free(key_copy);
        try self.object.put(allocator, key_copy, converted);
    }

    /// Удаляет ключ `key` из объекта. Возвращает `true`, если ключ существовал.
    pub fn remove(self: *Value, key: []const u8) bool {
        return switch (self.*) {
            .object => |*obj| obj.orderedRemove(key),
            else => false,
        };
    }

    /// Добавляет `value` в конец массива.
    pub fn append(self: *Value, allocator: Allocator, value: anytype) MutateError!void {
        return self.appendWithOwnership(allocator, value, .standalone);
    }

    fn appendWithOwnership(self: *Value, allocator: Allocator, value: anytype, ownership: Ownership) MutateError!void {
        if (self.* != .array) return error.NotAnArray;
        var converted = try fromZig(allocator, value);
        errdefer if (ownership == .standalone) converted.deinit(allocator);
        try self.array.append(allocator, converted);
    }

    // -------------------------------------------------------------------------
    // Пути (`server.host`, `users[0].name`, `a\.b["k[0]"]`)
    // -------------------------------------------------------------------------

    /// Возвращает значение по пути `path_str`.
    pub fn getPath(self: Value, path_str: []const u8) PathError!Value {
        const ptr = try getPathPtrConst(&self, path_str);
        return ptr.*;
    }

    /// Возвращает значение по пути `path_str`, приведённое к типу `T`.
    pub fn getPathAs(self: Value, comptime T: type, path_str: []const u8) AccessError!T {
        return (try self.getPath(path_str)).as(T);
    }

    /// Возвращает значение по пути `path_str` как `T`; при отсутствии ключа/индекса возвращает `fallback`.
    /// Ошибки типов, переполнения и синтаксиса пути не скрываются.
    pub fn getPathOr(self: Value, comptime T: type, path_str: []const u8, fallback: T) AccessError!T {
        const val = self.getPath(path_str) catch |err| switch (err) {
            error.KeyNotFound, error.IndexOutOfBounds => return fallback,
            else => |e| return e,
        };
        return val.as(T);
    }

    /// Возвращает изменяемый указатель на значение по пути `path_str`.
    pub fn getPathPtr(self: *Value, path_str: []const u8) PathError!*Value {
        var cur: *Value = self;
        var it = PathIterator.init(path_str);
        while (try it.nextNoAlloc()) |seg| {
            switch (seg) {
                .key => |k| {
                    if (cur.* != .object) return error.NotAnObject;
                    cur = cur.object.getPtr(k) orelse return error.KeyNotFound;
                },
                .index => |idx| {
                    if (cur.* != .array) return error.NotAnArray;
                    if (idx >= cur.array.items.len) return error.IndexOutOfBounds;
                    cur = &cur.array.items[idx];
                },
            }
        }
        return cur;
    }

    fn getPathPtrConst(self: *const Value, path_str: []const u8) PathError!*const Value {
        var cur: *const Value = self;
        var it = PathIterator.init(path_str);
        while (try it.nextNoAlloc()) |seg| {
            switch (seg) {
                .key => |k| {
                    if (cur.* != .object) return error.NotAnObject;
                    cur = cur.object.getPtr(k) orelse return error.KeyNotFound;
                },
                .index => |idx| {
                    if (cur.* != .array) return error.NotAnArray;
                    if (idx >= cur.array.items.len) return error.IndexOutOfBounds;
                    cur = &cur.array.items[idx];
                },
            }
        }
        return cur;
    }

    /// Проверяет, существует ли путь `path_str` в документе.
    pub fn hasPath(self: Value, path_str: []const u8) bool {
        _ = self.getPath(path_str) catch return false;
        return true;
    }

    /// Возвращает строку по пути `path_str`.
    pub fn getPathString(self: Value, path_str: []const u8) AccessError![]const u8 {
        return (try self.getPath(path_str)).asString();
    }

    /// Возвращает целое число типа `T` по пути `path_str`.
    pub fn getPathInt(self: Value, comptime T: type, path_str: []const u8) AccessError!T {
        return (try self.getPath(path_str)).asInt(T);
    }

    /// Возвращает число с плавающей точкой `T` по пути `path_str`.
    pub fn getPathFloat(self: Value, comptime T: type, path_str: []const u8) AccessError!T {
        return (try self.getPath(path_str)).asFloat(T);
    }

    /// Возвращает логическое значение по пути `path_str`.
    pub fn getPathBool(self: Value, path_str: []const u8) AccessError!bool {
        return (try self.getPath(path_str)).asBool();
    }

    /// Проверяет синтаксис пути и совместимость типов существующих узлов ДО начала любых мутаций.
    fn prevalidateSetPath(self: *const Value, allocator: Allocator, path_str: []const u8) MutateError!void {
        var it = PathIterator.init(path_str);
        var bufs: [2][256]u8 = undefined;
        var slot: usize = 0;
        var cur: ?*const Value = self;
        var prev_opt = try it.nextInto(&bufs[slot], allocator) orelse return error.InvalidPath;
        defer prev_opt.deinit(allocator);

        while (true) {
            const next_slot = 1 - slot;
            const next_opt = try it.nextInto(&bufs[next_slot], allocator);
            if (cur) |node| {
                switch (prev_opt.segment) {
                    .key => |k| {
                        if (node.* != .object) {
                            if (next_opt) |n| n.deinit(allocator);
                            return error.NotAnObject;
                        }
                        cur = node.object.getPtr(k);
                    },
                    .index => |idx| {
                        if (node.* != .array) {
                            if (next_opt) |n| n.deinit(allocator);
                            return error.NotAnArray;
                        }
                        if (idx >= node.array.items.len) {
                            if (next_opt) |n| n.deinit(allocator);
                            return error.IndexOutOfBounds;
                        }
                        cur = &node.array.items[idx];
                    },
                }
            } else {
                // В ещё не созданной ветке допустимы только объектные ключи, а не индексы массивов.
                if (prev_opt.segment == .index) {
                    if (next_opt) |n| n.deinit(allocator);
                    return error.NotAnArray;
                }
            }
            if (next_opt) |n| {
                prev_opt.deinit(allocator);
                prev_opt = n;
                slot = next_slot;
            } else {
                break;
            }
        }
    }

    /// Устанавливает значение по пути `path_str` (автоматически создаёт отсутствующие промежуточные объекты).
    ///
    /// Перед мутацией выполняется полная проверка пути и конвертация значения,
    /// поэтому при ошибке исходное дерево остаётся неизменным.
    pub fn setPath(self: *Value, allocator: Allocator, path_str: []const u8, value: anytype) MutateError!void {
        return self.setPathWithOwnership(allocator, path_str, value, .standalone);
    }

    fn setPathWithOwnership(
        self: *Value,
        allocator: Allocator,
        path_str: []const u8,
        value: anytype,
        ownership: Ownership,
    ) MutateError!void {
        if (path_str.len == 0) {
            var converted = try fromZig(allocator, value);
            errdefer if (ownership == .standalone) converted.deinit(allocator);
            if (ownership == .standalone) self.deinit(allocator);
            self.* = converted;
            return;
        }

        try self.prevalidateSetPath(allocator, path_str);

        var converted = try fromZig(allocator, value);
        errdefer if (ownership == .standalone) converted.deinit(allocator);

        var it = PathIterator.init(path_str);
        var bufs: [2][256]u8 = undefined;
        var slot: usize = 0;
        var cur: *Value = self;
        var prev_opt = try it.nextInto(&bufs[slot], allocator) orelse return error.InvalidPath;
        defer prev_opt.deinit(allocator);

        while (true) {
            const next_slot = 1 - slot;
            const next_opt = try it.nextInto(&bufs[next_slot], allocator);
            if (next_opt) |next_seg| {
                switch (prev_opt.segment) {
                    .key => |k| {
                        if (cur.object.getPtr(k)) |child| {
                            cur = child;
                        } else {
                            const key_copy = allocator.dupe(u8, k) catch |err| {
                                next_seg.deinit(allocator);
                                return err;
                            };
                            errdefer if (ownership == .standalone) allocator.free(key_copy);
                            cur.object.put(allocator, key_copy, .empty_object) catch |err| {
                                next_seg.deinit(allocator);
                                return err;
                            };
                            cur = cur.object.getPtr(key_copy).?;
                        }
                    },
                    .index => |idx| {
                        cur = &cur.array.items[idx];
                    },
                }
                prev_opt.deinit(allocator);
                prev_opt = next_seg;
                slot = next_slot;
            } else {
                switch (prev_opt.segment) {
                    .key => |k| {
                        if (cur.object.getPtr(k)) |existing| {
                            if (ownership == .standalone) existing.deinit(allocator);
                            existing.* = converted;
                            return;
                        }
                        const key_copy = try allocator.dupe(u8, k);
                        errdefer if (ownership == .standalone) allocator.free(key_copy);
                        try cur.object.put(allocator, key_copy, converted);
                        return;
                    },
                    .index => |idx| {
                        if (ownership == .standalone) cur.array.items[idx].deinit(allocator);
                        cur.array.items[idx] = converted;
                        return;
                    },
                }
            }
        }
    }

    /// Удаляет поле объекта или элемент массива по пути `path_str`.
    /// Возвращает `true`, если цель существовала и была удалена.
    ///
    /// Примечание: неэкранированные ключи не ограничены по длине;
    /// экранированные ключи декодируются в стековый буфер 256 байт (при превышении возвращается `error.InvalidPath`).
    pub fn removePath(self: *Value, path_str: []const u8) PathError!bool {
        if (path_str.len == 0) return error.InvalidPath;

        var it = PathIterator.init(path_str);
        var bufs: [2][256]u8 = undefined;
        var slot: usize = 0;
        var cur: *Value = self;
        var prev = (try it.nextNoAllocInto(&bufs[slot])) orelse return error.InvalidPath;

        while (true) {
            const next_slot = 1 - slot;
            const next_seg = (try it.nextNoAllocInto(&bufs[next_slot])) orelse break;
            switch (prev) {
                .key => |k| {
                    if (cur.* != .object) return false;
                    cur = cur.object.getPtr(k) orelse return false;
                },
                .index => |idx| {
                    if (cur.* != .array) return false;
                    if (idx >= cur.array.items.len) return false;
                    cur = &cur.array.items[idx];
                },
            }
            prev = next_seg;
            slot = next_slot;
        }

        return switch (prev) {
            .key => |k| switch (cur.*) {
                .object => |*obj| obj.orderedRemove(k),
                else => false,
            },
            .index => |idx| switch (cur.*) {
                .array => |*arr| {
                    if (idx >= arr.items.len) return false;
                    _ = arr.orderedRemove(idx);
                    return true;
                },
                else => false,
            },
        };
    }

    // -------------------------------------------------------------------------
    // RFC 6901 JSON Pointer
    // -------------------------------------------------------------------------

    /// Возвращает значение по RFC 6901 JSON Pointer (например, `"/server/port"` или `"/users/0/name"`).
    pub fn getPointer(self: Value, ptr_str: []const u8) PointerError!Value {
        const ptr = try pointer_mod.getPointerConst(&self, ptr_str);
        return ptr.*;
    }

    /// Возвращает изменяемый указатель по RFC 6901 JSON Pointer.
    pub fn getPointerPtr(self: *Value, ptr_str: []const u8) PointerError!*Value {
        return pointer_mod.getPointerMut(self, ptr_str);
    }

    // -------------------------------------------------------------------------
    // Клонирование, сравнение и слияние
    // -------------------------------------------------------------------------

    /// Выполняет глубокую независимую копию `self` в `allocator` с полной защитой от утечек при OOM.
    pub fn clone(self: Value, allocator: Allocator) Allocator.Error!Value {
        return switch (self) {
            .null => .null,
            .bool => |b| .{ .bool = b },
            .integer => |i| .{ .integer = i },
            .float => |f| .{ .float = f },
            .number_string => |s| .{ .number_string = try allocator.dupe(u8, s) },
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            .array => |arr| {
                var new_arr: Array = .empty;
                errdefer {
                    for (new_arr.items) |*item| item.deinit(allocator);
                    new_arr.deinit(allocator);
                }
                try new_arr.ensureTotalCapacity(allocator, arr.items.len);
                for (arr.items) |item| {
                    var child = try item.clone(allocator);
                    errdefer child.deinit(allocator);
                    new_arr.appendAssumeCapacity(child);
                }
                return .{ .array = new_arr };
            },
            .object => |obj| {
                var new_obj: Object = .empty;
                errdefer {
                    var it = new_obj.iterator();
                    while (it.next()) |e| {
                        allocator.free(e.key_ptr.*);
                        e.value_ptr.deinit(allocator);
                    }
                    new_obj.deinit(allocator);
                }
                try new_obj.ensureTotalCapacity(allocator, obj.count());
                var it = obj.iterator();
                while (it.next()) |entry| {
                    const key_copy = try allocator.dupe(u8, entry.key_ptr.*);
                    errdefer allocator.free(key_copy);
                    var val_copy = try entry.value_ptr.clone(allocator);
                    errdefer val_copy.deinit(allocator);
                    new_obj.putAssumeCapacity(key_copy, val_copy);
                }
                return .{ .object = new_obj };
            },
        };
    }

    /// Проверяет глубокое структурное равенство двух JSON-значений.
    ///
    /// Порядок ключей в объектах не имеет значения.
    /// Числа сравниваются точно между `integer`, `float` и `number_string`
    /// (например, `integer(9007199254740993) != float(9007199254740992.0)`).
    pub fn eql(a: Value, b: Value) bool {
        if (a.isNumber() and b.isNumber()) {
            return numbersEql(a, b);
        }
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .bool => |x| x == b.bool,
            .string => |x| std.mem.eql(u8, x, b.string),
            .array => |x| {
                if (x.items.len != b.array.items.len) return false;
                for (x.items, b.array.items) |ia, ib| {
                    if (!ia.eql(ib)) return false;
                }
                return true;
            },
            .object => |x| {
                if (x.count() != b.object.count()) return false;
                var it = x.iterator();
                while (it.next()) |entry| {
                    const other_val = b.object.get(entry.key_ptr.*) orelse return false;
                    if (!entry.value_ptr.eql(other_val)) return false;
                }
                return true;
            },
            .integer, .float, .number_string => unreachable,
        };
    }

    /// Объединяет `patch` в `self`, глубоко клонируя вставляемые значения.
    ///
    /// Для стандартного RFC 7396 JSON Merge Patch (где `null` удаляет ключи) используйте `mergePatch`.
    pub fn merge(self: *Value, allocator: Allocator, patch: Value, options: MergeOptions) Allocator.Error!void {
        return self.mergeWithOwnership(allocator, patch, options, .standalone);
    }

    /// Объединяет `overlay` поверх `base` в новый `Document` без лишних рекурсивных `deinit` на арене.
    pub fn mergeToDocument(allocator: Allocator, base: Value, overlay: Value, options: MergeOptions) Allocator.Error!Document {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();
        var root = try base.clone(aa);
        try root.mergeWithOwnership(aa, overlay, options, .arena_backed);
        return .{
            .arena = arena,
            .root = root,
        };
    }

    fn mergeWithOwnership(
        self: *Value,
        allocator: Allocator,
        patch: Value,
        options: MergeOptions,
        ownership: Ownership,
    ) Allocator.Error!void {
        if (self.* == .object and patch == .object) {
            var it = patch.object.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                const pv = entry.value_ptr.*;
                if (self.object.getPtr(k)) |existing| {
                    if (options.recursive and
                        ((existing.* == .object and pv == .object) or
                            (existing.* == .array and pv == .array and options.arrays == .append)))
                    {
                        try existing.mergeWithOwnership(allocator, pv, options, ownership);
                    } else {
                        var cloned = try pv.clone(allocator);
                        errdefer if (ownership == .standalone) cloned.deinit(allocator);
                        if (ownership == .standalone) existing.deinit(allocator);
                        existing.* = cloned;
                    }
                } else {
                    const key_copy = try allocator.dupe(u8, k);
                    errdefer if (ownership == .standalone) allocator.free(key_copy);
                    var cloned = try pv.clone(allocator);
                    errdefer if (ownership == .standalone) cloned.deinit(allocator);
                    try self.object.put(allocator, key_copy, cloned);
                }
            }
            return;
        }
        if (self.* == .array and patch == .array and options.arrays == .append) {
            try self.array.ensureUnusedCapacity(allocator, patch.array.items.len);
            for (patch.array.items) |item| {
                var cloned = try item.clone(allocator);
                errdefer if (ownership == .standalone) cloned.deinit(allocator);
                self.array.appendAssumeCapacity(cloned);
            }
            return;
        }
        var cloned = try patch.clone(allocator);
        errdefer if (ownership == .standalone) cloned.deinit(allocator);
        if (ownership == .standalone) self.deinit(allocator);
        self.* = cloned;
    }

    /// Пользовательский хук сериализации для `serializer.Writer`.
    ///
    /// При `sort_keys = true`:
    /// - до 64 ключей сортируются на стеке без аллокаций;
    /// - свыше 64 ключей используется `jw.allocator`, а если он `null` — безаллокационный O(N²) проход.
    pub fn jsonStringify(self: Value, jw: anytype) StringifyError!void {
        switch (self) {
            .null => try jw.writeNull(),
            .bool => |b| try jw.writeBool(b),
            .integer => |i| try jw.writeInt(i),
            .float => |f| try jw.writeFloat(f),
            .number_string => |s| try jw.writeRaw(s),
            .string => |s| try jw.writeString(s),
            .array => |arr| {
                try jw.beginArray();
                for (arr.items) |item| {
                    try item.jsonStringify(jw);
                }
                try jw.endArray();
            },
            .object => |obj| {
                try jw.beginObject();
                const count = obj.count();
                if (jw.options.sort_keys and count > 1) {
                    if (count <= 64) {
                        var stack_keys: [64][]const u8 = undefined;
                        const keys = stack_keys[0..count];
                        @memcpy(keys, obj.keys());
                        sortKeysLex(keys);
                        for (keys) |k| {
                            try jw.objectField(k);
                            try obj.get(k).?.jsonStringify(jw);
                        }
                    } else if (jw.allocator) |gpa| {
                        const keys = try gpa.alloc([]const u8, count);
                        defer gpa.free(keys);
                        @memcpy(keys, obj.keys());
                        sortKeysLex(keys);
                        for (keys) |k| {
                            try jw.objectField(k);
                            try obj.get(k).?.jsonStringify(jw);
                        }
                    } else {
                        // Безаллокационный резервный вариант O(N^2) для больших объектов без аллокатора.
                        var prev: ?[]const u8 = null;
                        var emitted: usize = 0;
                        while (emitted < count) : (emitted += 1) {
                            var best: ?[]const u8 = null;
                            for (obj.keys()) |k| {
                                if (prev) |p| {
                                    if (std.mem.order(u8, k, p) != .gt) continue;
                                }
                                if (best == null or std.mem.order(u8, k, best.?) == .lt) {
                                    best = k;
                                }
                            }
                            const chosen = best orelse break;
                            try jw.objectField(chosen);
                            try obj.get(chosen).?.jsonStringify(jw);
                            prev = chosen;
                        }
                    }
                } else {
                    var it = obj.iterator();
                    while (it.next()) |entry| {
                        try jw.objectField(entry.key_ptr.*);
                        try entry.value_ptr.jsonStringify(jw);
                    }
                }
                try jw.endObject();
            },
        }
    }
};

fn sortKeysLex(keys: [][]const u8) void {
    std.mem.sortUnstable([]const u8, keys, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.lessThan);
}

/// Владеющий контейнер динамического JSON-дерева со встроенным `ArenaAllocator`.
///
/// Все ресурсы документа освобождаются одним вызовом `defer doc.deinit()`.
pub const Document = struct {
    /// Встроенная арена, владеющая всеми строками и контейнерами `root`
    /// (кроме строк, заимствованных в режиме `AllocationStrategy.borrow_strings`).
    arena: std.heap.ArenaAllocator,
    /// Корневое JSON-значение документа.
    root: Value,

    /// Создаёт пустой JSON-объект `{}`.
    pub fn initObject(backing_allocator: Allocator) Document {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing_allocator),
            .root = .empty_object,
        };
    }

    /// Создаёт пустой JSON-массив `[]`.
    pub fn initArray(backing_allocator: Allocator) Document {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing_allocator),
            .root = .empty_array,
        };
    }

    /// Создаёт документ из любого поддерживаемого значения Zig (включая `Value` и `Document`).
    pub fn init(backing_allocator: Allocator, value: anytype) MutateError!Document {
        var arena = std.heap.ArenaAllocator.init(backing_allocator);
        errdefer arena.deinit();
        const root = try Value.fromZig(arena.allocator(), value);
        return .{
            .arena = arena,
            .root = root,
        };
    }

    /// Освобождает всю память, выделенную ареной документа.
    pub fn deinit(self: Document) void {
        self.arena.deinit();
    }

    /// Возвращает аллокатор внутренней арены.
    pub inline fn allocator(self: *Document) Allocator {
        return self.arena.allocator();
    }

    pub inline fn getType(self: Document) ValueType {
        return self.root.getType();
    }

    pub inline fn len(self: Document) usize {
        return self.root.len();
    }

    pub inline fn isEmpty(self: Document) bool {
        return self.root.isEmpty();
    }

    pub inline fn has(self: Document, key: []const u8) bool {
        return self.root.has(key);
    }

    pub inline fn get(self: Document, key: []const u8) ?Value {
        return self.root.get(key);
    }

    pub inline fn getAs(self: Document, comptime T: type, key: []const u8) AccessError!T {
        return self.root.getAs(T, key);
    }

    pub inline fn getOr(self: Document, comptime T: type, key: []const u8, fallback: T) AccessError!T {
        return self.root.getOr(T, key, fallback);
    }

    pub inline fn getPtr(self: *Document, key: []const u8) ?*Value {
        return self.root.getPtr(key);
    }

    pub inline fn at(self: Document, index: usize) ?Value {
        return self.root.at(index);
    }

    pub inline fn atPtr(self: *Document, index: usize) ?*Value {
        return self.root.atPtr(index);
    }

    pub inline fn arrayItems(self: Document) AccessError![]const Value {
        return self.root.arrayItems();
    }

    pub inline fn objectIterator(self: *const Document) AccessError!Object.Iterator {
        return self.root.objectIterator();
    }

    pub inline fn getString(self: Document, key: []const u8) AccessError![]const u8 {
        return self.root.getString(key);
    }

    pub inline fn getInt(self: Document, comptime T: type, key: []const u8) AccessError!T {
        return self.root.getInt(T, key);
    }

    pub inline fn getFloat(self: Document, comptime T: type, key: []const u8) AccessError!T {
        return self.root.getFloat(T, key);
    }

    pub inline fn getBool(self: Document, key: []const u8) AccessError!bool {
        return self.root.getBool(key);
    }

    pub inline fn getArray(self: Document, key: []const u8) AccessError!Array {
        return self.root.getArray(key);
    }

    pub inline fn getObject(self: Document, key: []const u8) AccessError!Object {
        return self.root.getObject(key);
    }

    pub inline fn getStringOr(self: Document, key: []const u8, fallback: []const u8) []const u8 {
        return self.root.getStringOr(key, fallback);
    }

    pub inline fn getIntOr(self: Document, comptime T: type, key: []const u8, fallback: T) T {
        return self.root.getIntOr(T, key, fallback);
    }

    pub inline fn getFloatOr(self: Document, comptime T: type, key: []const u8, fallback: T) T {
        return self.root.getFloatOr(T, key, fallback);
    }

    pub inline fn getBoolOr(self: Document, key: []const u8, fallback: bool) bool {
        return self.root.getBoolOr(key, fallback);
    }

    /// Устанавливает поле `key` корневого объекта, копируя строки в арену документа.
    pub fn set(self: *Document, key: []const u8, value: anytype) MutateError!void {
        return self.root.putWithOwnership(self.arena.allocator(), key, value, .arena_backed);
    }

    /// Удаляет поле `key` из корневого объекта.
    pub fn remove(self: *Document, key: []const u8) bool {
        return self.root.remove(key);
    }

    /// Добавляет элемент `value` в корневой массив.
    pub fn append(self: *Document, value: anytype) MutateError!void {
        return self.root.appendWithOwnership(self.arena.allocator(), value, .arena_backed);
    }

    pub inline fn getPath(self: Document, path_str: []const u8) PathError!Value {
        return self.root.getPath(path_str);
    }

    pub inline fn getPathAs(self: Document, comptime T: type, path_str: []const u8) AccessError!T {
        return self.root.getPathAs(T, path_str);
    }

    pub inline fn getPathOr(self: Document, comptime T: type, path_str: []const u8, fallback: T) AccessError!T {
        return self.root.getPathOr(T, path_str, fallback);
    }

    pub inline fn getPathPtr(self: *Document, path_str: []const u8) PathError!*Value {
        return self.root.getPathPtr(path_str);
    }

    pub inline fn hasPath(self: Document, path_str: []const u8) bool {
        return self.root.hasPath(path_str);
    }

    pub inline fn getPathString(self: Document, path_str: []const u8) AccessError![]const u8 {
        return self.root.getPathString(path_str);
    }

    pub inline fn getPathInt(self: Document, comptime T: type, path_str: []const u8) AccessError!T {
        return self.root.getPathInt(T, path_str);
    }

    pub inline fn getPathFloat(self: Document, comptime T: type, path_str: []const u8) AccessError!T {
        return self.root.getPathFloat(T, path_str);
    }

    pub inline fn getPathBool(self: Document, path_str: []const u8) AccessError!bool {
        return self.root.getPathBool(path_str);
    }

    /// Устанавливает значение по пути `path_str` (автоматически создаёт промежуточные объекты).
    pub fn setPath(self: *Document, path_str: []const u8, value: anytype) MutateError!void {
        return self.root.setPathWithOwnership(self.arena.allocator(), path_str, value, .arena_backed);
    }

    /// Удаляет значение по пути `path_str`.
    pub fn removePath(self: *Document, path_str: []const u8) PathError!bool {
        return self.root.removePath(path_str);
    }

    /// Возвращает значение по RFC 6901 JSON Pointer (`"/server/port"`).
    pub inline fn getPointer(self: Document, ptr_str: []const u8) PointerError!Value {
        return self.root.getPointer(ptr_str);
    }

    /// Возвращает изменяемый указатель по RFC 6901 JSON Pointer.
    pub inline fn getPointerPtr(self: *Document, ptr_str: []const u8) PointerError!*Value {
        return self.root.getPointerPtr(ptr_str);
    }

    /// Транзакционно применяет RFC 6902 JSON Patch к документу.
    /// При любой ошибке исходный документ остаётся полностью неизменным.
    pub fn patch(self: *Document, patch_val: Value) PatchError!void {
        return self.patchWith(patch_val, null);
    }

    /// Транзакционно применяет RFC 6902 JSON Patch с необязательной диагностикой `PatchDiagnostics`.
    pub fn patchWith(self: *Document, patch_val: Value, diag: ?*PatchDiagnostics) PatchError!void {
        const updated = try pointer_mod.applyPatchWith(self.arena.child_allocator, self.root, patch_val, diag);
        self.arena.deinit();
        self.* = updated;
    }

    /// Применяет RFC 7396 JSON Merge Patch к документу (значение `null` удаляет ключи объектов).
    /// При ошибке исходный документ остаётся неизменным.
    pub fn mergePatch(self: *Document, patch_val: Value) Allocator.Error!void {
        const updated = try pointer_mod.mergePatch(self.arena.child_allocator, self.root, patch_val);
        self.arena.deinit();
        self.* = updated;
    }

    /// Объединяет `patch_val` в документ согласно `options`.
    pub fn merge(self: *Document, patch_val: Value, options: MergeOptions) Allocator.Error!void {
        return self.root.mergeWithOwnership(self.arena.allocator(), patch_val, options, .arena_backed);
    }

    /// Объединяет другой `Document` в текущий.
    pub fn mergeDocument(self: *Document, other: Document, options: MergeOptions) Allocator.Error!void {
        return self.root.mergeWithOwnership(self.arena.allocator(), other.root, options, .arena_backed);
    }

    /// Создаёт глубокую независимую копию документа.
    pub fn clone(self: Document, backing_allocator: Allocator) Allocator.Error!Document {
        var new_arena = std.heap.ArenaAllocator.init(backing_allocator);
        errdefer new_arena.deinit();
        const new_root = try self.root.clone(new_arena.allocator());
        return .{
            .arena = new_arena,
            .root = new_root,
        };
    }

    /// Проверяет глубокое структурное равенство двух документов.
    pub inline fn eql(self: Document, other: Document) bool {
        return self.root.eql(other.root);
    }

    /// Десериализует документ в типизированный результат `Parsed(T)`.
    pub fn toStruct(self: Document, comptime T: type, backing_allocator: Allocator) ParseError!reflection_mod.Parsed(T) {
        return reflection_mod.parseFromValue(T, backing_allocator, self.root, .{});
    }

    /// Сериализует документ в компактную JSON-строку (освобождается через `backing_allocator.free`).
    pub fn stringify(self: Document, backing_allocator: Allocator) StringifyError![]u8 {
        return serializer_mod.stringifyAlloc(backing_allocator, self.root, .{});
    }

    /// Сериализует документ в форматированную JSON-строку (освобождается через `backing_allocator.free`).
    pub fn stringifyPretty(self: Document, backing_allocator: Allocator) StringifyError![]u8 {
        return serializer_mod.stringifyAlloc(backing_allocator, self.root, .{ .pretty = true });
    }

    /// Записывает документ в поток `writer`.
    pub fn writeTo(self: Document, writer: *std.Io.Writer, options: StringifyOptions, scratch: ?Allocator) StringifyError!void {
        return serializer_mod.writeValue(writer, self.root, options, scratch);
    }

    /// Хук сериализации для `serializer.Writer`.
    pub fn jsonStringify(self: Document, jw: anytype) StringifyError!void {
        return self.root.jsonStringify(jw);
    }
};

fn floatToIntExact(comptime T: type, f: f64) AccessError!T {
    if (!std.math.isFinite(f)) return error.InvalidNumber;
    if (@trunc(f) != f) return error.TypeMismatch;
    const info = @typeInfo(T).int;
    if (info.bits > 128) return error.Overflow;
    const min_f: f64 = -170141183460469231731687303715884105728.0;
    const max_excl_f: f64 = 170141183460469231731687303715884105728.0;
    if (f < min_f or f >= max_excl_f) return error.Overflow;
    const i: i128 = @intFromFloat(f);
    return std.math.cast(T, i) orelse error.Overflow;
}

fn numbersEql(a: Value, b: Value) bool {
    switch (a) {
        .integer => |ia| switch (b) {
            .integer => |ib| return ia == ib,
            .float => |fb| return intEqualsFloat(ia, fb),
            .number_string => |sb| return intEqualsNumberString(ia, sb),
            else => unreachable,
        },
        .float => |fa| switch (b) {
            .integer => |ib| return intEqualsFloat(ib, fa),
            .float => |fb| return fa == fb,
            .number_string => |sb| return floatEqualsNumberString(fa, sb),
            else => unreachable,
        },
        .number_string => |sa| switch (b) {
            .integer => |ib| return intEqualsNumberString(ib, sa),
            .float => |fb| return floatEqualsNumberString(fb, sa),
            .number_string => |sb| return numberStringsEql(sa, sb),
            else => unreachable,
        },
        else => unreachable,
    }
}

fn intEqualsFloat(i: i64, f: f64) bool {
    if (!std.math.isFinite(f)) return false;
    if (@trunc(f) != f) return false;
    if (f < -9223372036854775808.0 or f >= 9223372036854775808.0) return false;
    const fi: i64 = @intFromFloat(f);
    return fi == i;
}

fn intEqualsNumberString(i: i64, s: []const u8) bool {
    const parsed = parser_mod.decimalSliceToInt(i64, s) catch return false;
    return parsed == i;
}

fn floatEqualsNumberString(f: f64, s: []const u8) bool {
    if (parser_mod.decimalSliceToInt(i128, s)) |si| {
        if (!std.math.isFinite(f) or @trunc(f) != f) return false;
        const min_f: f64 = -170141183460469231731687303715884105728.0;
        const max_excl_f: f64 = 170141183460469231731687303715884105728.0;
        if (f < min_f or f >= max_excl_f) return false;
        return @as(i128, @intFromFloat(f)) == si;
    } else |_| {}
    const parsed = std.fmt.parseFloat(f64, s) catch return false;
    return parsed == f;
}

fn numberStringsEql(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const ca = CanonicalDecimal.parse(a) orelse return false;
    const cb = CanonicalDecimal.parse(b) orelse return false;
    if (ca.is_zero and cb.is_zero) return true;
    if (ca.negative != cb.negative or ca.exp != cb.exp or ca.sig_len != cb.sig_len) return false;
    var i: usize = 0;
    while (i < ca.sig_len) : (i += 1) {
        if (ca.digitAt(i) != cb.digitAt(i)) return false;
    }
    return true;
}

const CanonicalDecimal = struct {
    int_part: []const u8,
    frac_part: []const u8,
    first_nz: usize,
    sig_len: usize,
    exp: i128,
    negative: bool,
    is_zero: bool,

    inline fn digitAt(self: CanonicalDecimal, offset: usize) u8 {
        const idx = self.first_nz + offset;
        return if (idx < self.int_part.len) self.int_part[idx] else self.frac_part[idx - self.int_part.len];
    }

    fn parse(s: []const u8) ?CanonicalDecimal {
        if (s.len == 0) return null;
        var i: usize = 0;
        var neg = false;
        if (s[i] == '-') {
            neg = true;
            i += 1;
            if (i >= s.len) return null;
        }
        const int_start = i;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
        const int_part = s[int_start..i];
        if (int_part.len == 0) return null;

        var frac_part: []const u8 = "";
        if (i < s.len and s[i] == '.') {
            i += 1;
            const frac_start = i;
            while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
            frac_part = s[frac_start..i];
            if (frac_part.len == 0) return null;
        }
        var exp: i128 = 0;
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            i += 1;
            var exp_neg = false;
            if (i < s.len and (s[i] == '+' or s[i] == '-')) {
                exp_neg = s[i] == '-';
                i += 1;
            }
            const exp_start = i;
            while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {}
            if (i == exp_start) return null;
            const e = std.fmt.parseInt(i128, s[exp_start..i], 10) catch return null;
            exp = if (exp_neg) -e else e;
        }
        if (i != s.len) return null;

        const total = int_part.len + frac_part.len;
        var first_nz: usize = 0;
        while (first_nz < total) : (first_nz += 1) {
            const d = if (first_nz < int_part.len) int_part[first_nz] else frac_part[first_nz - int_part.len];
            if (d != '0') break;
        }
        if (first_nz == total) {
            return .{
                .int_part = int_part,
                .frac_part = frac_part,
                .first_nz = 0,
                .sig_len = 0,
                .exp = 0,
                .negative = false,
                .is_zero = true,
            };
        }
        var last_nz = total - 1;
        while (last_nz > first_nz) : (last_nz -= 1) {
            const d = if (last_nz < int_part.len) int_part[last_nz] else frac_part[last_nz - int_part.len];
            if (d != '0') break;
        }
        const sig_len = last_nz - first_nz + 1;
        const normalized_exp = exp + @as(i128, @intCast(int_part.len)) - 1 - @as(i128, @intCast(first_nz));
        return .{
            .int_part = int_part,
            .frac_part = frac_part,
            .first_nz = first_nz,
            .sig_len = sig_len,
            .exp = normalized_exp,
            .negative = neg,
            .is_zero = false,
        };
    }
};

test "value equality across numeric representations" {
    try std.testing.expect((Value{ .integer = 42 }).eql(.{ .float = 42.0 }));
    try std.testing.expect(!(Value{ .integer = 9007199254740993 }).eql(.{ .float = 9007199254740992.0 }));
    try std.testing.expect((Value{ .integer = 42 }).eql(.{ .number_string = "4.2e1" }));
    try std.testing.expect((Value{ .number_string = "1.500e2" }).eql(.{ .number_string = "150" }));
    try std.testing.expect((Value{ .number_string = "-0.0" }).eql(.{ .number_string = "0e5" }));
    try std.testing.expect(!(Value{ .integer = 9007199254740993 }).eql(.{ .number_string = "9007199254740992.0" }));
}
