//! Рефлексия на этапе компиляции (`comptime`) для автоматической сериализации,
//! десериализации, стратегий именования, извлечения без DOM, валидации по типу,
//! частичного обновления структур и глубокого клонирования в арену.

const std = @import("std");
const Allocator = std.mem.Allocator;
const options_mod = @import("options.zig");
const diag_mod = @import("diagnostics.zig");
const parser_mod = @import("parser.zig");
const path_mod = @import("path.zig");
const value_mod = @import("value.zig");
const naming_mod = @import("naming.zig");

pub const ParseOptions = options_mod.ParseOptions;
pub const ExtractOptions = options_mod.ExtractOptions;
pub const StringifyOptions = options_mod.StringifyOptions;
pub const NamingStrategy = naming_mod.NamingStrategy;
pub const ParseError = diag_mod.ParseError;
pub const ExtractError = diag_mod.ExtractError;
pub const StringifyError = diag_mod.StringifyError;
pub const ValueKind = diag_mod.ValueKind;
pub const ErrorKind = diag_mod.ErrorKind;
pub const Parser = parser_mod.Parser;
pub const PathIterator = path_mod.PathIterator;
pub const Value = value_mod.Value;

/// Владеющая обёртка, возвращаемая типизированными функциями парсинга, извлечения и загрузки.
///
/// Внутренний `ArenaAllocator` хранится inline (без дополнительной аллокации).
/// Освободите все ресурсы одним вызовом `defer parsed.deinit();`.
pub fn Parsed(comptime T: type) type {
    return struct {
        /// Встроенная арена, владеющая строками, срезами и коллекциями `value`
        /// (в режиме `.borrow_strings` неэкранированные строки заимствуются из внешнего буфера).
        arena: std.heap.ArenaAllocator,
        /// Десериализованное значение типа `T`.
        value: T,

        /// Освобождает всю память, связанную с этим результатом.
        pub fn deinit(self: @This()) void {
            self.arena.deinit();
        }

        /// Транзакционно обновляет поля `self.value` из частичного JSON-объекта `source`.
        ///
        /// Отсутствующие поля сохраняют текущие значения. При любой ошибке `self.value`
        /// остаётся неизменным. Новые строки и срезы выделяются в `self.arena`; старая память
        /// внутри арены безопасно освобождается при вызове `self.deinit()`.
        pub fn update(self: *@This(), source: []const u8) ParseError!void {
            return self.updateWith(source, .{});
        }

        /// Транзакционно обновляет поля `self.value` с пользовательскими настройками `options`.
        pub fn updateWith(self: *@This(), source: []const u8, options: ParseOptions) ParseError!void {
            var parser = try Parser.init(source, options);
            var tmp = self.value;
            try updateTyped(T, &tmp, &parser, self.arena.allocator());
            try parser.expectEnd();
            self.value = tmp;
        }
    };
}

/// Метаданные поля структуры, вычисленные на этапе компиляции.
pub const FieldMeta = struct {
    json_name: []const u8,
    skip: bool = false,
    skip_serialize: bool = false,
    skip_deserialize: bool = false,
    skip_null: bool = false,
    skip_default: bool = false,
};

/// Проверяет корректность `T.json_fields` и отсутствие дубликатов имён при `strategy == .original`.
pub fn validateStructMeta(comptime T: type) void {
    const info = @typeInfo(T).@"struct";
    if (info.is_tuple) return;

    if (@hasDecl(T, "json_fields")) {
        const jf = T.json_fields;
        const jf_info = @typeInfo(@TypeOf(jf));
        if (jf_info != .@"struct") {
            @compileError("'" ++ @typeName(T) ++ ".json_fields' must be a struct literal.");
        }
        inline for (jf_info.@"struct".field_names) |cfg_name| {
            comptime var found = false;
            inline for (info.field_names) |f_name| {
                if (comptime std.mem.eql(u8, cfg_name, f_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                @compileError("Unknown field '" ++ cfg_name ++ "' in '" ++ @typeName(T) ++ ".json_fields'.");
            }
        }
    }

    comptime var seen_names: [info.field_names.len][]const u8 = undefined;
    comptime var seen_count: usize = 0;

    inline for (info.field_names, info.field_types, info.field_attrs) |f_name, f_type, f_attrs| {
        const meta = comptime getFieldMetaUnchecked(T, f_name, .original);
        if ((meta.skip or meta.skip_deserialize) and f_attrs.defaultValue(f_type) == null and @typeInfo(f_type) != .optional) {
            @compileError("Skipped field '" ++ @typeName(T) ++ "." ++ f_name ++ "' must have a default value or be optional.");
        }
        if (!(meta.skip or (meta.skip_serialize and meta.skip_deserialize))) {
            inline for (0..seen_count) |k| {
                if (comptime std.mem.eql(u8, seen_names[k], meta.json_name)) {
                    @compileError("Duplicate JSON field name '" ++ meta.json_name ++ "' in struct '" ++ @typeName(T) ++ "'.");
                }
            }
            seen_names[seen_count] = meta.json_name;
            seen_count += 1;
        }
    }
}

/// Проверяет отсутствие конфликтующих JSON-имён полей структуры `T` при заданной `NamingStrategy`.
pub fn validateNaming(comptime T: type, comptime strategy: NamingStrategy) void {
    comptime validateStructMeta(T);
    if (comptime namingConflictName(T, strategy)) |bad| {
        @compileError("Conflicting JSON field name '" ++ bad ++ "' in struct '" ++ @typeName(T) ++ "' under naming strategy ." ++ @tagName(strategy) ++ ".");
    }
}

fn namingConflictName(comptime T: type, comptime strategy: NamingStrategy) ?[]const u8 {
    const info = @typeInfo(T).@"struct";
    if (info.is_tuple) return null;
    comptime var seen_names: [info.field_names.len][]const u8 = undefined;
    comptime var seen_count: usize = 0;

    inline for (info.field_names, info.field_types) |f_name, f_type| {
        if (f_type == void) continue;
        const meta = comptime getFieldMetaUnchecked(T, f_name, strategy);
        if (!(meta.skip or (meta.skip_serialize and meta.skip_deserialize))) {
            inline for (0..seen_count) |k| {
                if (comptime std.mem.eql(u8, seen_names[k], meta.json_name)) {
                    return meta.json_name;
                }
            }
            seen_names[seen_count] = meta.json_name;
            seen_count += 1;
        }
    }
    return null;
}

fn getFieldMetaUnchecked(comptime T: type, comptime field_name: []const u8, comptime strategy: NamingStrategy) FieldMeta {
    var meta: FieldMeta = .{
        .json_name = naming_mod.convertName(strategy, field_name),
    };
    if (@hasDecl(T, "json_fields")) {
        const jf = T.json_fields;
        if (@hasField(@TypeOf(jf), field_name)) {
            const cfg = @field(jf, field_name);
            const CfgT = @TypeOf(cfg);
            if (@hasField(CfgT, "rename")) {
                // Явное rename всегда имеет приоритет над стратегией naming.
                meta.json_name = cfg.rename;
            }
            if (@hasField(CfgT, "skip")) {
                meta.skip = cfg.skip;
            }
            if (@hasField(CfgT, "skip_serialize")) {
                meta.skip_serialize = cfg.skip_serialize;
            }
            if (@hasField(CfgT, "skip_deserialize")) {
                meta.skip_deserialize = cfg.skip_deserialize;
            }
            if (@hasField(CfgT, "skip_null")) {
                meta.skip_null = cfg.skip_null;
            }
            if (@hasField(CfgT, "skip_default")) {
                meta.skip_default = cfg.skip_default;
            }
        }
    }
    return meta;
}

/// Возвращает валидированные метаданные поля `field_name` структуры `T` с учётом `strategy`.
pub fn getFieldMeta(comptime T: type, comptime field_name: []const u8, comptime strategy: NamingStrategy) FieldMeta {
    comptime validateStructMeta(T);
    return comptime getFieldMetaUnchecked(T, field_name, strategy);
}

/// Возвращает индексы полей структуры `T`, отсортированные по JSON-имени на этапе компиляции.
pub fn sortedFieldIndices(comptime T: type, comptime strategy: NamingStrategy) [@typeInfo(T).@"struct".field_names.len]usize {
    const info = @typeInfo(T).@"struct";
    const N = info.field_names.len;
    var indices: [N]usize = undefined;
    var names: [N][]const u8 = undefined;
    for (info.field_names, 0..) |fname, i| {
        indices[i] = i;
        names[i] = getFieldMetaUnchecked(T, fname, strategy).json_name;
    }
    var i: usize = 1;
    while (i < N) : (i += 1) {
        const key_idx = indices[i];
        const key_name = names[key_idx];
        var j = i;
        while (j > 0 and std.mem.order(u8, names[indices[j - 1]], key_name) == .gt) : (j -= 1) {
            indices[j] = indices[j - 1];
        }
        indices[j] = key_idx;
    }
    return indices;
}

/// Строит `std.StaticStringMap(usize)` для быстрого поиска полей структур с `> 6` полями.
fn buildFieldIndexMap(comptime T: type, comptime strategy: NamingStrategy) std.StaticStringMap(usize) {
    comptime {
        const s = @typeInfo(T).@"struct";
        var count: usize = 0;
        for (s.field_names, s.field_types) |fname, ftype| {
            if (ftype == void) continue;
            const meta = getFieldMetaUnchecked(T, fname, strategy);
            if (!meta.skip and !meta.skip_deserialize) count += 1;
        }
        var kvs: [count]struct { []const u8, usize } = undefined;
        var k: usize = 0;
        for (s.field_names, s.field_types, 0..) |fname, ftype, i| {
            if (ftype == void) continue;
            const meta = getFieldMetaUnchecked(T, fname, strategy);
            if (!meta.skip and !meta.skip_deserialize) {
                kvs[k] = .{ meta.json_name, i };
                k += 1;
            }
        }
        return std.StaticStringMap(usize).initComptime(kvs);
    }
}

/// Возвращает `true`, если тип `T` требует выделения памяти в куче при десериализации.
pub fn needsAllocation(comptime T: type) bool {
    if (T == Value) return true;
    return switch (@typeInfo(T)) {
        .bool, .null, .void, .int, .comptime_int, .float, .comptime_float, .@"enum" => false,
        .optional => |opt| needsAllocation(opt.child),
        .array => |arr| needsAllocation(arr.child),
        .vector => |vec| needsAllocation(vec.child),
        .pointer => true,
        .@"struct" => |s| {
            if (arrayListElementType(T) != null or managedArrayListElementType(T) != null) return true;
            if (stringMapValueType(T) != null or managedStringMapValueType(T) != null) return true;
            if (std.meta.hasFn(T, "jsonParse") or std.meta.hasFn(T, "jsonParseFromValue")) return true;
            inline for (s.field_types) |ft| {
                if (needsAllocation(ft)) return true;
            }
            return false;
        },
        .@"union" => |u| {
            if (std.meta.hasFn(T, "jsonParse") or std.meta.hasFn(T, "jsonParseFromValue")) return true;
            inline for (u.field_types) |ft| {
                if (needsAllocation(ft)) return true;
            }
            return false;
        },
        else => true,
    };
}

/// Возвращает `true`, если `T` или любой его вложенный тип определяет кастомный `jsonParse`/`jsonParseFromValue`.
pub fn hasCustomParser(comptime T: type) bool {
    if (T == Value) return false;
    return switch (@typeInfo(T)) {
        .bool, .null, .void, .int, .comptime_int, .float, .comptime_float => false,
        .optional => |opt| hasCustomParser(opt.child),
        .array => |arr| hasCustomParser(arr.child),
        .vector => |vec| hasCustomParser(vec.child),
        .pointer => |ptr| switch (ptr.size) {
            .one, .slice => hasCustomParser(ptr.child),
            else => false,
        },
        .@"enum" => std.meta.hasFn(T, "jsonParse") or std.meta.hasFn(T, "jsonParseFromValue"),
        .@"union" => |u| {
            if (std.meta.hasFn(T, "jsonParse") or std.meta.hasFn(T, "jsonParseFromValue")) return true;
            inline for (u.field_types) |ft| {
                if (hasCustomParser(ft)) return true;
            }
            return false;
        },
        .@"struct" => |s| {
            if (std.meta.hasFn(T, "jsonParse") or std.meta.hasFn(T, "jsonParseFromValue")) return true;
            if (comptime arrayListElementType(T)) |E| return hasCustomParser(E);
            if (comptime stringMapValueType(T)) |V| return hasCustomParser(V);
            inline for (s.field_types) |ft| {
                if (hasCustomParser(ft)) return true;
            }
            return false;
        },
        else => false,
    };
}

// -----------------------------------------------------------------------------
// Обнаружение стандартных коллекций
// -----------------------------------------------------------------------------

/// Если `T` является `std.ArrayList(E)`, возвращает `E`; иначе `null`.
pub fn arrayListElementType(comptime T: type) ?type {
    if (@typeInfo(T) != .@"struct") return null;
    if (@hasField(T, "items") and @hasField(T, "capacity") and @hasDecl(T, "append") and @hasDecl(T, "deinit")) {
        const items_info = @typeInfo(@FieldType(T, "items"));
        if (items_info == .pointer and items_info.pointer.size == .slice) {
            const Elem = items_info.pointer.child;
            if (T == std.ArrayList(Elem)) {
                return Elem;
            }
        }
    }
    return null;
}

/// Если `T` является `std.array_list.Managed(E)`, возвращает `E`; иначе `null`.
pub fn managedArrayListElementType(comptime T: type) ?type {
    if (@typeInfo(T) != .@"struct") return null;
    if (@hasField(T, "items") and @hasField(T, "capacity") and @hasField(T, "allocator")) {
        const items_info = @typeInfo(@FieldType(T, "items"));
        if (items_info == .pointer and items_info.pointer.size == .slice) {
            const Elem = items_info.pointer.child;
            if (T == std.array_list.Managed(Elem)) {
                return Elem;
            }
        }
    }
    return null;
}

/// Если `T` является `std.StringHashMapUnmanaged(V)` или `std.StringArrayHashMapUnmanaged(V)`, возвращает `V`.
pub fn stringMapValueType(comptime T: type) ?type {
    if (@typeInfo(T) != .@"struct") return null;
    if (@hasDecl(T, "Entry") and @hasDecl(T, "getOrPut") and @hasDecl(T, "iterator")) {
        const Entry = T.Entry;
        if (@typeInfo(Entry) == .@"struct" and @hasField(Entry, "value_ptr") and @hasField(Entry, "key_ptr")) {
            const kp_info = @typeInfo(@FieldType(Entry, "key_ptr"));
            const vp_info = @typeInfo(@FieldType(Entry, "value_ptr"));
            if (kp_info == .pointer and vp_info == .pointer) {
                const V = vp_info.pointer.child;
                if (T == std.StringHashMapUnmanaged(V) or T == std.StringArrayHashMapUnmanaged(V)) {
                    return V;
                }
            }
        }
    }
    return null;
}

/// Если `T` является управляемым `std.StringHashMap(V)`, возвращает `V`.
pub fn managedStringMapValueType(comptime T: type) ?type {
    if (@typeInfo(T) != .@"struct") return null;
    if (@hasField(T, "unmanaged") and @hasField(T, "allocator") and @hasDecl(T, "iterator")) {
        const Unmanaged = @FieldType(T, "unmanaged");
        if (comptime stringMapValueType(Unmanaged)) |V| {
            if (T == std.StringHashMap(V)) {
                return V;
            }
        }
    }
    return null;
}

// -----------------------------------------------------------------------------
// Типизированное сравнение (для `skip_default`)
// -----------------------------------------------------------------------------

/// Структурное сравнение двух значений одного типа `T` (используется для `skip_default`).
pub fn eqlTyped(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .void, .null => return true,
        .bool, .int, .@"enum" => return a == b,
        .float => {
            if (std.math.isNan(a) and std.math.isNan(b)) return true;
            return a == b;
        },
        .optional => |opt| {
            if (a) |va| {
                if (b) |vb| return eqlTyped(opt.child, va, vb);
                return false;
            }
            return b == null;
        },
        .pointer => |ptr| switch (ptr.size) {
            .slice => {
                if (a.len != b.len) return false;
                if (ptr.child == u8) return std.mem.eql(u8, a, b);
                for (a, b) |ea, eb| {
                    if (!eqlTyped(ptr.child, ea, eb)) return false;
                }
                return true;
            },
            .one => return eqlTyped(ptr.child, a.*, b.*),
            else => return a == b,
        },
        .array => |arr| {
            for (a, b) |ea, eb| {
                if (!eqlTyped(arr.child, ea, eb)) return false;
            }
            return true;
        },
        .vector => |vec| {
            const aa: [vec.len]vec.child = a;
            const bb: [vec.len]vec.child = b;
            return eqlTyped([vec.len]vec.child, aa, bb);
        },
        .@"struct" => |s| {
            if (comptime arrayListElementType(T)) |E| {
                return eqlTyped([]const E, a.items, b.items);
            }
            if (comptime stringMapValueType(T)) |V| {
                if (a.count() != b.count()) return false;
                var it = a.iterator();
                while (it.next()) |e| {
                    const bv = b.get(e.key_ptr.*) orelse return false;
                    if (!eqlTyped(V, e.value_ptr.*, bv)) return false;
                }
                return true;
            }
            inline for (s.field_names, s.field_types) |fname, ftype| {
                if (!eqlTyped(ftype, @field(a, fname), @field(b, fname))) return false;
            }
            return true;
        },
        .@"union" => |u| {
            if (u.tag_type) |Tag| {
                if (@as(Tag, a) != @as(Tag, b)) return false;
                inline for (u.field_names, u.field_types) |fname, ftype| {
                    if (a == @field(Tag, fname)) {
                        return eqlTyped(ftype, @field(a, fname), @field(b, fname));
                    }
                }
                unreachable;
            }
            return false;
        },
        else => return false,
    }
}

// -----------------------------------------------------------------------------
// Типизированная десериализация (обобщённая для *Parser и *StreamParser)
// -----------------------------------------------------------------------------

/// Разбирает JSON-строку `input` в владеющий `Parsed(T)`.
pub fn parseFromSlice(
    comptime T: type,
    allocator: Allocator,
    input: []const u8,
    options: ParseOptions,
) ParseError!Parsed(T) {
    var parser = try Parser.init(input, options);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const value = try parseTyped(T, &parser, arena.allocator());
    try parser.expectEnd();
    return .{
        .arena = arena,
        .value = value,
    };
}

/// Разбирает значение типа `T` из `parser` (`*Parser` или `*StreamParser`) с выделением в `allocator`.
pub fn parseTyped(comptime T: type, parser: anytype, allocator: Allocator) ParseError!T {
    const info = @typeInfo(T);
    switch (info) {
        .bool => {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "bool", .eof);
            if (b == 't') {
                try parser.expectLiteral("true");
                return true;
            }
            if (b == 'f') {
                try parser.expectLiteral("false");
                return false;
            }
            return parser.fail(error.TypeMismatch, parser.currentOffset(), "bool", try parser.peekKind());
        },
        .null => {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "null", .eof);
            if (b != 'n') return parser.fail(error.TypeMismatch, parser.currentOffset(), "null", try parser.peekKind());
            try parser.expectLiteral("null");
            return null;
        },
        .void => {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "null", .eof);
            if (b == 'n') {
                try parser.expectLiteral("null");
                return {};
            }
            if (b == '{') {
                parser.consumeByte();
                if ((try parser.peekByte()) != '}') {
                    return parser.fail(error.TypeMismatch, parser.currentOffset(), "{}", try parser.peekKind());
                }
                parser.consumeByte();
                return {};
            }
            return parser.fail(error.TypeMismatch, parser.currentOffset(), "null or {}", try parser.peekKind());
        },
        .int, .comptime_int => {
            const kind = try parser.peekKind();
            const start = parser.currentOffset();
            if (kind == .eof) return parser.fail(error.UnexpectedEof, start, @typeName(T), .eof);
            if (kind != .number) return parser.fail(error.TypeMismatch, start, @typeName(T), kind);
            const tok = try parser.scanNumber();
            return parser_mod.parseNumberToInt(T, tok) catch |err| switch (err) {
                error.Overflow => return parser.failDetail(error.Overflow, start, @typeName(T), .number, "Number '{s}' overflows {s}.", .{ tok.slice, @typeName(T) }),
                error.TypeMismatch => return parser.failDetail(error.TypeMismatch, start, @typeName(T), .float, "Expected integer {s}, found fractional number '{s}'.", .{ @typeName(T), tok.slice }),
                else => return parser.fail(err, start, @typeName(T), .number),
            };
        },
        .float, .comptime_float => {
            const kind = try parser.peekKind();
            const start = parser.currentOffset();
            if (kind == .eof) return parser.fail(error.UnexpectedEof, start, @typeName(T), .eof);
            if (kind != .number) return parser.fail(error.TypeMismatch, start, @typeName(T), kind);
            const tok = try parser.scanNumber();
            return parser_mod.parseNumberToFloat(T, tok) catch |err| switch (err) {
                error.Overflow => return parser.failDetail(error.Overflow, start, @typeName(T), .number, "Number '{s}' overflows {s}.", .{ tok.slice, @typeName(T) }),
                else => return parser.fail(err, start, @typeName(T), .number),
            };
        },
        .optional => |opt| {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), @typeName(T), .eof);
            if (b == 'n') {
                try parser.expectLiteral("null");
                return null;
            }
            return try parseTyped(opt.child, parser, allocator);
        },
        .@"enum" => |e| {
            if (std.meta.hasFn(T, "jsonParse")) {
                return T.jsonParse(allocator, parser, parser.options);
            }
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                const v = try Value.parseValue(parser, allocator);
                return T.jsonParseFromValue(allocator, v, parser.options);
            }
            const start = parser.currentOffset();
            const kind = try parser.peekKind();
            switch (kind) {
                .eof => return parser.fail(error.UnexpectedEof, start, @typeName(T), .eof),
                .string => {
                    var stack_buf: [256]u8 = undefined;
                    const tok = try parser.parseKeyTemp(allocator, &stack_buf);
                    defer if (tok.allocated) allocator.free(tok.slice);
                    return std.meta.stringToEnum(T, tok.slice) orelse {
                        return parser.failDetail(error.InvalidEnumTag, start, @typeName(T), .string, "Unknown enum tag '{s}' for {s}.", .{ tok.slice, @typeName(T) });
                    };
                },
                .number => {
                    const tok = try parser.scanNumber();
                    const n = parser_mod.parseNumberToInt(e.tag_type, tok) catch {
                        return parser.fail(error.InvalidEnumTag, start, @typeName(T), .number);
                    };
                    if (e.mode == .nonexhaustive) {
                        return @fromBackingInt(n);
                    }
                    return std.enums.fromInt(T, n) orelse {
                        return parser.failDetail(error.InvalidEnumTag, start, @typeName(T), .number, "Invalid enum value {d} for {s}.", .{ n, @typeName(T) });
                    };
                },
                else => return parser.fail(error.TypeMismatch, start, @typeName(T), kind),
            }
        },
        .@"union" => |u| {
            if (std.meta.hasFn(T, "jsonParse")) {
                return T.jsonParse(allocator, parser, parser.options);
            }
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                const v = try Value.parseValue(parser, allocator);
                return T.jsonParseFromValue(allocator, v, parser.options);
            }
            const Tag = u.tag_type orelse @compileError("Cannot deserialize untagged union '" ++ @typeName(T) ++ "'.");
            _ = Tag;
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), @typeName(T), .eof);
            if (b != '{') return parser.fail(error.TypeMismatch, parser.currentOffset(), "object", try parser.peekKind());

            try parser.enterContainer();
            defer parser.leaveContainer();
            parser.consumeByte(); // '{'

            const key_pos = parser.currentOffset();
            const nb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "union tag", .eof);
            if (nb == '}') return parser.failDetail(error.SyntaxError, parser.currentOffset(), "union tag", .object, "Empty object cannot represent tagged union {s}.", .{@typeName(T)});
            if (nb != '"') return parser.fail(error.SyntaxError, parser.currentOffset(), "union tag string", try parser.peekKind());

            var stack_buf: [256]u8 = undefined;
            const tag_tok = try parser.parseKeyTemp(allocator, &stack_buf);
            defer if (tag_tok.allocated) allocator.free(tag_tok.slice);
            try parser.expectColon();

            parser.pushKey(tag_tok.slice);
            defer parser.popPath();

            var result: ?T = null;
            inline for (u.field_names, u.field_types) |fname, ftype| {
                if (std.mem.eql(u8, fname, tag_tok.slice)) {
                    if (ftype == void) {
                        const pb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "{}", .eof);
                        if (pb == '{') {
                            parser.consumeByte();
                            if ((try parser.peekByte()) != '}') {
                                return parser.fail(error.SyntaxError, parser.currentOffset(), "'}'", try parser.peekKind());
                            }
                            parser.consumeByte();
                        } else if (pb == 'n') {
                            try parser.expectLiteral("null");
                        } else {
                            return parser.fail(error.TypeMismatch, parser.currentOffset(), "{} or null", try parser.peekKind());
                        }
                        result = @unionInit(T, fname, {});
                    } else {
                        result = @unionInit(T, fname, try parseTyped(ftype, parser, allocator));
                    }
                    break;
                }
            }
            if (result == null) {
                return parser.failDetail(error.InvalidEnumTag, key_pos, @typeName(T), .string, "Unknown union tag '{s}' for {s}.", .{ tag_tok.slice, @typeName(T) });
            }

            const end_b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "'}'", .eof);
            if (end_b == ',') {
                if (parser.options.allow_trailing_commas) {
                    parser.consumeByte();
                    if ((try parser.peekByte()) == '}') {
                        parser.consumeByte();
                        return result.?;
                    }
                }
                return parser.failDetail(error.SyntaxError, parser.currentOffset(), "'}'", .object, "Tagged union {s} object must contain exactly one key.", .{@typeName(T)});
            }
            if (end_b != '}') {
                return parser.fail(error.SyntaxError, parser.currentOffset(), "'}'", .unknown);
            }
            parser.consumeByte();
            return result.?;
        },
        .@"struct" => |s| {
            if (T == Value) {
                return Value.parseValue(parser, allocator);
            }
            if (std.meta.hasFn(T, "jsonParse")) {
                return T.jsonParse(allocator, parser, parser.options);
            }
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                const v = try Value.parseValue(parser, allocator);
                return T.jsonParseFromValue(allocator, v, parser.options);
            }
            if (comptime arrayListElementType(T)) |E| {
                return parseArrayList(T, E, parser, allocator);
            }
            if (comptime managedArrayListElementType(T)) |_| {
                @compileError("Cannot deserialize into managed std.array_list.Managed; use unmanaged std.ArrayList instead.");
            }
            if (comptime stringMapValueType(T)) |V| {
                return parseStringMap(T, V, parser, allocator);
            }
            if (comptime managedStringMapValueType(T)) |_| {
                @compileError("Cannot deserialize into managed std.StringHashMap; use std.StringHashMapUnmanaged or std.StringArrayHashMapUnmanaged instead.");
            }
            if (s.is_tuple) {
                return parseTuple(T, parser, allocator);
            }
            return switch (parser.options.naming) {
                inline else => |strategy| parseStructWithStrategy(T, strategy, parser, allocator),
            };
        },
        .array => |arr| {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), @typeName(T), .eof);
            if (b == '"') {
                if (arr.child != u8) return parser.fail(error.TypeMismatch, parser.currentOffset(), "array", .string);
                const start = parser.currentOffset();
                var stack_buf: [256]u8 = undefined;
                const tok = try parser.parseKeyTemp(allocator, &stack_buf);
                defer if (tok.allocated) allocator.free(tok.slice);
                if (tok.slice.len != arr.len) {
                    return parser.failDetail(error.LengthMismatch, start, @typeName(T), .string, "Expected string of length {d}, found {d}.", .{ arr.len, tok.slice.len });
                }
                var out: T = undefined;
                @memcpy(&out, tok.slice);
                return out;
            }
            if (b != '[') return parser.fail(error.TypeMismatch, parser.currentOffset(), "array", try parser.peekKind());

            try parser.enterContainer();
            defer parser.leaveContainer();
            parser.consumeByte(); // '['

            var out: T = undefined;
            var count: usize = 0;
            if ((try parser.peekByte()) != ']') {
                while (true) {
                    if (count >= arr.len) {
                        return parser.failDetail(error.LengthMismatch, parser.currentOffset(), @typeName(T), .array, "Array has more than {d} elements.", .{arr.len});
                    }
                    parser.pushIndex(count);
                    defer parser.popPath();
                    out[count] = try parseTyped(arr.child, parser, allocator);
                    count += 1;

                    const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "',' or ']'", .eof);
                    if (sep == ',') {
                        parser.consumeByte();
                        if (parser.options.allow_trailing_commas and (try parser.peekByte()) == ']') {
                            break;
                        }
                        continue;
                    }
                    if (sep == ']') break;
                    return parser.fail(error.SyntaxError, parser.currentOffset(), "',' or ']'", .unknown);
                }
            }
            if (count != arr.len) {
                return parser.failDetail(error.LengthMismatch, parser.currentOffset(), @typeName(T), .array, "Expected {d} array elements, found {d}.", .{ arr.len, count });
            }
            parser.consumeByte(); // ']'
            return out;
        },
        .vector => |vec| {
            const arr = try parseTyped([vec.len]vec.child, parser, allocator);
            return arr;
        },
        .pointer => |ptr| switch (ptr.size) {
            .one => {
                const res = try allocator.create(ptr.child);
                res.* = try parseTyped(ptr.child, parser, allocator);
                return res;
            },
            .slice => {
                const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), @typeName(T), .eof);
                if (b == '"') {
                    if (ptr.child != u8) return parser.fail(error.TypeMismatch, parser.currentOffset(), "array", .string);
                    if (ptr.sentinel()) |sentinel| {
                        var stack_buf: [256]u8 = undefined;
                        const tok = try parser.parseKeyTemp(allocator, &stack_buf);
                        defer if (tok.allocated) allocator.free(tok.slice);
                        const copy = try allocator.allocSentinel(u8, tok.slice.len, sentinel);
                        @memcpy(copy, tok.slice);
                        return copy;
                    }
                    const strategy: options_mod.AllocationStrategy = if (ptr.attrs.@"const")
                        parser.options.allocation
                    else
                        .copy_strings;
                    const s = try parser.parseString(allocator, strategy);
                    if (ptr.attrs.@"const") return s;
                    return @constCast(s);
                }
                if (b != '[') return parser.fail(error.TypeMismatch, parser.currentOffset(), "array", try parser.peekKind());

                try parser.enterContainer();
                defer parser.leaveContainer();
                parser.consumeByte(); // '['

                var list: std.ArrayList(ptr.child) = .empty;
                if ((try parser.peekByte()) != ']') {
                    var idx: usize = 0;
                    while (true) {
                        parser.pushIndex(idx);
                        defer parser.popPath();
                        try list.append(allocator, try parseTyped(ptr.child, parser, allocator));
                        idx += 1;

                        const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "',' or ']'", .eof);
                        if (sep == ',') {
                            parser.consumeByte();
                            if (parser.options.allow_trailing_commas and (try parser.peekByte()) == ']') {
                                break;
                            }
                            continue;
                        }
                        if (sep == ']') break;
                        return parser.fail(error.SyntaxError, parser.currentOffset(), "',' or ']'", .unknown);
                    }
                }
                parser.consumeByte(); // ']'
                if (ptr.sentinel()) |sentinel| {
                    return try list.toOwnedSliceSentinel(allocator, sentinel);
                }
                return try list.toOwnedSlice(allocator);
            },
            else => @compileError("Cannot deserialize into pointer type '" ++ @typeName(T) ++ "'."),
        },
        else => @compileError("Cannot deserialize unsupported type '" ++ @typeName(T) ++ "'."),
    }
}

fn parseTuple(comptime T: type, parser: anytype, allocator: Allocator) ParseError!T {
    const s = @typeInfo(T).@"struct";
    const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "array", .eof);
    if (b != '[') return parser.fail(error.TypeMismatch, parser.currentOffset(), "array", try parser.peekKind());

    try parser.enterContainer();
    defer parser.leaveContainer();
    parser.consumeByte(); // '['

    var result: T = undefined;
    inline for (s.field_types, 0..) |ftype, i| {
        if (i > 0) {
            const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "','", .eof);
            if (sep == ']') {
                return parser.failDetail(error.LengthMismatch, parser.currentOffset(), @typeName(T), .array, "Tuple expected {d} elements, found {d}.", .{ s.field_types.len, i });
            }
            if (sep != ',') return parser.fail(error.SyntaxError, parser.currentOffset(), "','", .unknown);
            parser.consumeByte();
        } else if ((try parser.peekByte()) == ']') {
            return parser.failDetail(error.LengthMismatch, parser.currentOffset(), @typeName(T), .array, "Tuple expected {d} elements, found 0.", .{s.field_types.len});
        }
        parser.pushIndex(i);
        defer parser.popPath();
        result[i] = try parseTyped(ftype, parser, allocator);
    }

    const end_b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "']'", .eof);
    if (end_b == ',') {
        if (parser.options.allow_trailing_commas) {
            parser.consumeByte();
            if ((try parser.peekByte()) == ']') {
                parser.consumeByte();
                return result;
            }
        }
        return parser.failDetail(error.LengthMismatch, parser.currentOffset(), @typeName(T), .array, "Tuple expected {d} elements.", .{s.field_types.len});
    }
    if (end_b != ']') return parser.fail(error.SyntaxError, parser.currentOffset(), "']'", .unknown);
    parser.consumeByte();
    return result;
}

fn parseArrayList(comptime T: type, comptime E: type, parser: anytype, allocator: Allocator) ParseError!T {
    const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "array", .eof);
    if (b != '[') return parser.fail(error.TypeMismatch, parser.currentOffset(), "array", try parser.peekKind());

    try parser.enterContainer();
    defer parser.leaveContainer();
    parser.consumeByte(); // '['

    var list: T = .empty;
    if ((try parser.peekByte()) != ']') {
        var idx: usize = 0;
        while (true) {
            parser.pushIndex(idx);
            defer parser.popPath();
            try list.append(allocator, try parseTyped(E, parser, allocator));
            idx += 1;

            const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "',' or ']'", .eof);
            if (sep == ',') {
                parser.consumeByte();
                if (parser.options.allow_trailing_commas and (try parser.peekByte()) == ']') {
                    break;
                }
                continue;
            }
            if (sep == ']') break;
            return parser.fail(error.SyntaxError, parser.currentOffset(), "',' or ']'", .unknown);
        }
    }
    parser.consumeByte(); // ']'
    return list;
}

fn parseStringMap(comptime T: type, comptime V: type, parser: anytype, allocator: Allocator) ParseError!T {
    const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "object", .eof);
    if (b != '{') return parser.fail(error.TypeMismatch, parser.currentOffset(), "object", try parser.peekKind());

    try parser.enterContainer();
    defer parser.leaveContainer();
    parser.consumeByte(); // '{'

    var map: T = .empty;
    if ((try parser.peekByte()) == '}') {
        parser.consumeByte();
        return map;
    }

    while (true) {
        const key_pos = parser.currentOffset();
        const nb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "object key", .eof);
        if (nb != '"') return parser.fail(error.SyntaxError, parser.currentOffset(), "object key string", try parser.peekKind());

        const key = try parser.parseString(allocator, parser.options.allocation);
        try parser.expectColon();

        parser.pushKey(key);
        defer parser.popPath();

        const gop = try map.getOrPut(allocator, key);
        if (gop.found_existing) {
            switch (parser.options.duplicate_keys) {
                .@"error" => return parser.failDetail(error.DuplicateKey, key_pos, null, .object, "Duplicate object key '{s}'.", .{key}),
                .use_first => {
                    _ = try parseTyped(V, parser, allocator);
                },
                .use_last => {
                    gop.value_ptr.* = try parseTyped(V, parser, allocator);
                },
            }
        } else {
            gop.value_ptr.* = try parseTyped(V, parser, allocator);
        }

        const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "',' or '}'", .eof);
        if (sep == ',') {
            parser.consumeByte();
            if (parser.options.allow_trailing_commas and (try parser.peekByte()) == '}') {
                parser.consumeByte();
                return map;
            }
            continue;
        }
        if (sep == '}') {
            parser.consumeByte();
            return map;
        }
        return parser.fail(error.SyntaxError, parser.currentOffset(), "',' or '}'", .unknown);
    }
}

/// Быстрый поиск индекса поля: `StaticStringMap` для структур с `> 6` полями, `inline for` для малых.
fn lookupFieldIndex(comptime T: type, comptime strategy: NamingStrategy, key: []const u8) ?usize {
    const s = @typeInfo(T).@"struct";
    if (s.field_names.len > 6) {
        const map = comptime buildFieldIndexMap(T, strategy);
        return map.get(key);
    }
    inline for (s.field_names, s.field_types, 0..) |f_name, f_type, i| {
        if (f_type == void) continue;
        const meta = comptime getFieldMetaUnchecked(T, f_name, strategy);
        if (!meta.skip and !meta.skip_deserialize and std.mem.eql(u8, meta.json_name, key)) {
            return i;
        }
    }
    return null;
}

fn parseStructWithStrategy(
    comptime T: type,
    comptime strategy: NamingStrategy,
    parser: anytype,
    allocator: Allocator,
) ParseError!T {
    comptime validateStructMeta(T);
    if (comptime namingConflictName(T, strategy)) |bad| {
        return parser.failDetail(error.DuplicateKey, parser.currentOffset(), @typeName(T), .object, "Conflicting field name '{s}' under naming strategy .{s}.", .{ bad, @tagName(strategy) });
    }

    const s = @typeInfo(T).@"struct";
    const obj_start = parser.currentOffset();
    const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, obj_start, "object", .eof);
    if (b != '{') return parser.fail(error.TypeMismatch, obj_start, "object", try parser.peekKind());

    try parser.enterContainer();
    defer parser.leaveContainer();
    parser.consumeByte(); // '{'

    var result: T = undefined;
    var fields_seen: [s.field_names.len]bool = @splat(false);

    if ((try parser.peekByte()) != '}') {
        var key_stack_buf: [256]u8 = undefined;
        while (true) {
            const key_pos = parser.currentOffset();
            const nb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, key_pos, "object key", .eof);
            if (nb != '"') return parser.fail(error.SyntaxError, key_pos, "object key string", try parser.peekKind());

            const key_tok = try parser.parseKeyTemp(allocator, &key_stack_buf);
            defer if (key_tok.allocated) allocator.free(key_tok.slice);
            const key = key_tok.slice;
            try parser.expectColon();

            parser.pushKey(key);
            defer parser.popPath();

            if (lookupFieldIndex(T, strategy, key)) |matched_idx| {
                inline for (s.field_names, s.field_types, 0..) |f_name, f_type, i| {
                    if (matched_idx == i) {
                        if (fields_seen[i]) {
                            switch (parser.options.duplicate_keys) {
                                .@"error" => return parser.failDetail(error.DuplicateKey, key_pos, null, .object, "Duplicate field '{s}'.", .{key}),
                                .use_first => {
                                    _ = try parseTyped(f_type, parser, allocator);
                                },
                                .use_last => {
                                    @field(result, f_name) = try parseTyped(f_type, parser, allocator);
                                },
                            }
                        } else {
                            @field(result, f_name) = try parseTyped(f_type, parser, allocator);
                            fields_seen[i] = true;
                        }
                        break;
                    }
                }
            } else {
                if (parser.options.ignore_unknown_fields) {
                    try parser.skipValue();
                } else {
                    return parser.failDetail(error.UnknownField, key_pos, @typeName(T), .object, "Unknown field '{s}' in {s}.", .{ key, @typeName(T) });
                }
            }

            const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.currentOffset(), "',' or '}'", .eof);
            if (sep == ',') {
                parser.consumeByte();
                if (parser.options.allow_trailing_commas and (try parser.peekByte()) == '}') {
                    break;
                }
                continue;
            }
            if (sep == '}') break;
            return parser.fail(error.SyntaxError, parser.currentOffset(), "',' or '}'", .unknown);
        }
    }
    parser.consumeByte(); // '}'

    inline for (s.field_names, s.field_types, s.field_attrs, 0..) |f_name, f_type, f_attrs, i| {
        if (f_attrs.@"comptime") {
            @compileError("comptime fields are not supported for deserialization: '" ++ @typeName(T) ++ "." ++ f_name ++ "'.");
        }
        if (!fields_seen[i]) {
            if (f_attrs.defaultValue(f_type)) |default| {
                @field(result, f_name) = default;
            } else if (@typeInfo(f_type) == .optional) {
                @field(result, f_name) = null;
            } else if (f_type == void) {
                @field(result, f_name) = {};
            } else {
                const meta = comptime getFieldMetaUnchecked(T, f_name, strategy);
                return parser.failDetail(error.MissingField, obj_start, meta.json_name, .object, "Missing required field '{s}' in {s}.", .{ meta.json_name, @typeName(T) });
            }
        }
    }
    return result;
}

// -----------------------------------------------------------------------------
// Извлечение значения по пути без построения полного DOM (`extract`, `extractScalar`)
// -----------------------------------------------------------------------------

/// Извлекает значение типа `T` по пути `path_str` без построения полного дерева `Value`.
///
/// При `options.validate_full == true` (по умолчанию) проверяется синтаксис всего документа
/// до конца, даже если целевое значение найдено раньше.
pub fn extractFromSlice(
    comptime T: type,
    allocator: Allocator,
    input: []const u8,
    path_str: []const u8,
    options: ExtractOptions,
) ExtractError!Parsed(T) {
    var parser = try Parser.init(input, options.parse);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const value = try extractValueAtPath(T, &parser, arena.allocator(), path_str, options.validate_full, true);
    if (options.validate_full) {
        try parser.expectEnd();
    }
    return .{
        .arena = arena,
        .value = value,
    };
}

/// Извлекает скалярное значение `T` (не требующее аллокаций) по пути `path_str` с нулевыми аллокациями.
///
/// Ограничение: неэкранированные ключи не ограничены по длине;
/// экранированные ключи в пути декодируются в стековый буфер 256 байт
/// (при превышении возвращается `error.InvalidPath`; используйте `extract` для длинных экранированных ключей).
pub fn extractScalarFromSlice(
    comptime T: type,
    input: []const u8,
    path_str: []const u8,
    options: ExtractOptions,
) ExtractError!T {
    comptime {
        if (needsAllocation(T)) {
            @compileError("extractScalar only supports types that need no heap allocation; use extract() for '" ++ @typeName(T) ++ "'.");
        }
    }
    var parser = try Parser.init(input, options.parse);
    var empty_fba = std.heap.FixedBufferAllocator.init(&.{});
    const value = try extractValueAtPath(T, &parser, empty_fba.allocator(), path_str, options.validate_full, false);
    if (options.validate_full) {
        try parser.expectEnd();
    }
    return value;
}

fn extractValueAtPath(
    comptime T: type,
    parser: *Parser,
    allocator: Allocator,
    path_str: []const u8,
    validate_full: bool,
    comptime allow_alloc: bool,
) ExtractError!T {
    // Предварительно проверяем синтаксис всего пути без выделения массива сегментов.
    var check_it = PathIterator.init(path_str);
    var check_buf: [256]u8 = undefined;
    if (allow_alloc) {
        while (try check_it.nextInto(&check_buf, allocator)) |seg| seg.deinit(allocator);
    } else {
        while (try check_it.nextNoAllocInto(&check_buf)) |_| {}
    }

    return extractRecursive(T, parser, allocator, path_str, 0, false, validate_full, allow_alloc);
}

fn extractRecursive(
    comptime T: type,
    parser: *Parser,
    allocator: Allocator,
    path_str: []const u8,
    path_pos: usize,
    path_after_dot: bool,
    validate_full: bool,
    comptime allow_alloc: bool,
) ExtractError!T {
    var step_it: PathIterator = .{
        .path = path_str,
        .pos = path_pos,
        .after_dot = path_after_dot,
    };
    var seg_buf: [256]u8 = undefined;
    const maybe_seg: ?path_mod.OwnedSegment = if (allow_alloc)
        try step_it.nextInto(&seg_buf, allocator)
    else if (try step_it.nextNoAllocInto(&seg_buf)) |seg|
        .{ .segment = seg, .allocated = false }
    else
        null;
    defer if (allow_alloc) {
        if (maybe_seg) |s| s.deinit(allocator);
    };

    if (maybe_seg == null) {
        return try parseTyped(T, parser, allocator);
    }

    const head = maybe_seg.?.segment;
    switch (head) {
        .key => |target_key| {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "object", .eof);
            if (b != '{') {
                _ = parser.fail(error.TypeMismatch, parser.pos, "object", try parser.peekKind()) catch {};
                return error.NotAnObject;
            }

            try parser.enterContainer();
            defer parser.leaveContainer();
            parser.pos += 1; // '{'

            var found = false;
            var result: T = undefined;

            if ((try parser.peekByte()) != '}') {
                var key_stack_buf: [256]u8 = undefined;
                while (true) {
                    const key_pos = parser.pos;
                    const nb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, key_pos, "object key", .eof);
                    if (nb != '"') return parser.fail(error.SyntaxError, key_pos, "object key string", try parser.peekKind());

                    const key_tok_opt: ?parser_mod.StringToken = parser.parseKeyTemp(allocator, &key_stack_buf) catch |err| blk: {
                        if (!allow_alloc and err == error.OutOfMemory and target_key.len <= key_stack_buf.len) {
                            // Экранированный ключ длиннее 256 байт не может совпасть с target_key (<= 256 байт).
                            parser.pos = key_pos;
                            try parser.skipString();
                            try parser.expectColon();
                            try parser.skipValue();
                            break :blk null;
                        }
                        return err;
                    };

                    if (key_tok_opt) |key_tok| {
                        defer if (key_tok.allocated) allocator.free(key_tok.slice);
                        try parser.expectColon();

                        if (std.mem.eql(u8, key_tok.slice, target_key)) {
                            if (found) {
                                switch (parser.options.duplicate_keys) {
                                    .@"error" => return parser.failDetail(error.DuplicateKey, key_pos, null, .object, "Duplicate object key '{s}'.", .{target_key}),
                                    .use_first => {
                                        if (validate_full) try parser.skipValue();
                                    },
                                    .use_last => {
                                        parser.pushKey(target_key);
                                        defer parser.popPath();
                                        result = try extractRecursive(T, parser, allocator, path_str, step_it.pos, step_it.after_dot, validate_full, allow_alloc);
                                    },
                                }
                            } else {
                                parser.pushKey(target_key);
                                defer parser.popPath();
                                result = try extractRecursive(T, parser, allocator, path_str, step_it.pos, step_it.after_dot, validate_full, allow_alloc);
                                found = true;
                                if (!validate_full) return result;
                            }
                        } else {
                            try parser.skipValue();
                        }
                    }

                    const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "',' or '}'", .eof);
                    if (sep == ',') {
                        parser.pos += 1;
                        if (parser.options.allow_trailing_commas and (try parser.peekByte()) == '}') {
                            parser.pos += 1;
                            break;
                        }
                        continue;
                    }
                    if (sep == '}') {
                        parser.pos += 1;
                        break;
                    }
                    return parser.fail(error.SyntaxError, parser.pos, "',' or '}'", .unknown);
                }
            } else {
                parser.pos += 1;
            }

            if (!found) {
                return error.KeyNotFound;
            }
            return result;
        },
        .index => |target_idx| {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "array", .eof);
            if (b != '[') {
                _ = parser.fail(error.TypeMismatch, parser.pos, "array", try parser.peekKind()) catch {};
                return error.NotAnArray;
            }

            try parser.enterContainer();
            defer parser.leaveContainer();
            parser.pos += 1; // '['

            var found = false;
            var result: T = undefined;
            var idx: usize = 0;

            if ((try parser.peekByte()) != ']') {
                while (true) {
                    if (idx == target_idx) {
                        parser.pushIndex(idx);
                        defer parser.popPath();
                        result = try extractRecursive(T, parser, allocator, path_str, step_it.pos, step_it.after_dot, validate_full, allow_alloc);
                        found = true;
                        if (!validate_full) return result;
                    } else {
                        try parser.skipValue();
                    }
                    idx += 1;

                    const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "',' or ']'", .eof);
                    if (sep == ',') {
                        parser.pos += 1;
                        if (parser.options.allow_trailing_commas and (try parser.peekByte()) == ']') {
                            parser.pos += 1;
                            break;
                        }
                        continue;
                    }
                    if (sep == ']') {
                        parser.pos += 1;
                        break;
                    }
                    return parser.fail(error.SyntaxError, parser.pos, "',' or ']'", .unknown);
                }
            } else {
                parser.pos += 1;
            }

            if (!found) {
                return error.IndexOutOfBounds;
            }
            return result;
        },
    }
}

// -----------------------------------------------------------------------------
// Валидация по типу без материализации (`validateAs`, `matches`)
// -----------------------------------------------------------------------------

/// Проверяет соответствие JSON-строки `input` типу `T` без материализации значения и без heap-аллокаций.
///
/// Если `T` (или вложенный тип) определяет кастомный `jsonParse`/`jsonParseFromValue`,
/// выдаёт `@compileError` — используйте `validateAsAlloc`, чтобы избежать расхождений с реальным парсингом.
pub fn validateAs(comptime T: type, input: []const u8, options: ParseOptions) ParseError!void {
    comptime {
        if (hasCustomParser(T)) {
            @compileError("validateAs cannot verify custom jsonParse/jsonParseFromValue on '" ++ @typeName(T) ++ "' without allocating; use validateAsAlloc instead.");
        }
    }
    var parser = try Parser.init(input, options);
    try validateTyped(T, &parser);
    try parser.expectEnd();
}

/// Проверяет соответствие JSON-строки `input` типу `T` (поддерживает и кастомные хуки, и словари).
pub fn validateAsAlloc(comptime T: type, allocator: Allocator, input: []const u8, options: ParseOptions) ParseError!void {
    const parsed = try parseFromSlice(T, allocator, input, options);
    parsed.deinit();
}

/// Возвращает `true`, если `input` соответствует типу `T` (с нулевыми аллокациями).
pub fn matches(comptime T: type, input: []const u8, options: ParseOptions) bool {
    validateAs(T, input, options) catch return false;
    return true;
}

fn validateTyped(comptime T: type, parser: *Parser) ParseError!void {
    const info = @typeInfo(T);
    switch (info) {
        .bool => {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "bool", .eof);
            if (b == 't') return parser.expectLiteral("true");
            if (b == 'f') return parser.expectLiteral("false");
            return parser.fail(error.TypeMismatch, parser.pos, "bool", try parser.peekKind());
        },
        .null => {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "null", .eof);
            if (b != 'n') return parser.fail(error.TypeMismatch, parser.pos, "null", try parser.peekKind());
            return parser.expectLiteral("null");
        },
        .void => {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "null", .eof);
            if (b == 'n') return parser.expectLiteral("null");
            if (b == '{') {
                parser.pos += 1;
                if ((try parser.peekByte()) != '}') return parser.fail(error.TypeMismatch, parser.pos, "{}", try parser.peekKind());
                parser.pos += 1;
                return;
            }
            return parser.fail(error.TypeMismatch, parser.pos, "null or {}", try parser.peekKind());
        },
        .int, .comptime_int => {
            const start = parser.pos;
            const kind = try parser.peekKind();
            if (kind == .eof) return parser.fail(error.UnexpectedEof, start, @typeName(T), .eof);
            if (kind != .number) return parser.fail(error.TypeMismatch, start, @typeName(T), kind);
            const tok = try parser.scanNumber();
            _ = parser_mod.parseNumberToInt(T, tok) catch |err| switch (err) {
                error.Overflow => return parser.failDetail(error.Overflow, start, @typeName(T), .number, "Number '{s}' overflows {s}.", .{ tok.slice, @typeName(T) }),
                error.TypeMismatch => return parser.failDetail(error.TypeMismatch, start, @typeName(T), .float, "Expected integer {s}, found fractional number '{s}'.", .{ @typeName(T), tok.slice }),
                else => return parser.fail(err, start, @typeName(T), .number),
            };
        },
        .float, .comptime_float => {
            const start = parser.pos;
            const kind = try parser.peekKind();
            if (kind == .eof) return parser.fail(error.UnexpectedEof, start, @typeName(T), .eof);
            if (kind != .number) return parser.fail(error.TypeMismatch, start, @typeName(T), kind);
            const tok = try parser.scanNumber();
            _ = parser_mod.parseNumberToFloat(T, tok) catch |err| switch (err) {
                error.Overflow => return parser.failDetail(error.Overflow, start, @typeName(T), .number, "Number '{s}' overflows {s}.", .{ tok.slice, @typeName(T) }),
                else => return parser.fail(err, start, @typeName(T), .number),
            };
        },
        .optional => |opt| {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, @typeName(T), .eof);
            if (b == 'n') return parser.expectLiteral("null");
            return validateTyped(opt.child, parser);
        },
        .@"enum" => |e| {
            const start = parser.pos;
            const kind = try parser.peekKind();
            switch (kind) {
                .eof => return parser.fail(error.UnexpectedEof, start, @typeName(T), .eof),
                .string => {
                    var stack_buf: [256]u8 = undefined;
                    var empty_fba = std.heap.FixedBufferAllocator.init(&.{});
                    const tok = parser.parseKeyTemp(empty_fba.allocator(), &stack_buf) catch |err| switch (err) {
                        error.OutOfMemory => return parser.fail(error.InvalidEnumTag, start, @typeName(T), .string),
                        else => |e2| return e2,
                    };
                    if (std.meta.stringToEnum(T, tok.slice) == null) {
                        return parser.failDetail(error.InvalidEnumTag, start, @typeName(T), .string, "Unknown enum tag '{s}' for {s}.", .{ tok.slice, @typeName(T) });
                    }
                },
                .number => {
                    const tok = try parser.scanNumber();
                    const n = parser_mod.parseNumberToInt(e.tag_type, tok) catch {
                        return parser.fail(error.InvalidEnumTag, start, @typeName(T), .number);
                    };
                    if (e.mode != .nonexhaustive and std.enums.fromInt(T, n) == null) {
                        return parser.failDetail(error.InvalidEnumTag, start, @typeName(T), .number, "Invalid enum value {d} for {s}.", .{ n, @typeName(T) });
                    }
                },
                else => return parser.fail(error.TypeMismatch, start, @typeName(T), kind),
            }
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("Cannot validate untagged union '" ++ @typeName(T) ++ "'.");
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, @typeName(T), .eof);
            if (b != '{') return parser.fail(error.TypeMismatch, parser.pos, "object", try parser.peekKind());

            try parser.enterContainer();
            defer parser.leaveContainer();
            parser.pos += 1;

            const key_pos = parser.pos;
            const nb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "union tag", .eof);
            if (nb == '}') return parser.failDetail(error.SyntaxError, parser.pos, "union tag", .object, "Empty object cannot represent tagged union {s}.", .{@typeName(T)});
            if (nb != '"') return parser.fail(error.SyntaxError, parser.pos, "union tag string", try parser.peekKind());

            var stack_buf: [256]u8 = undefined;
            var empty_fba = std.heap.FixedBufferAllocator.init(&.{});
            const tag_tok = parser.parseKeyTemp(empty_fba.allocator(), &stack_buf) catch |err| switch (err) {
                error.OutOfMemory => return parser.fail(error.InvalidEnumTag, key_pos, @typeName(T), .string),
                else => |e2| return e2,
            };
            try parser.expectColon();

            parser.pushKey(tag_tok.slice);
            defer parser.popPath();

            var found = false;
            inline for (u.field_names, u.field_types) |fname, ftype| {
                if (std.mem.eql(u8, fname, tag_tok.slice)) {
                    found = true;
                    if (ftype == void) {
                        const pb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "{}", .eof);
                        if (pb == '{') {
                            parser.pos += 1;
                            if ((try parser.peekByte()) != '}') return parser.fail(error.SyntaxError, parser.pos, "'}'", try parser.peekKind());
                            parser.pos += 1;
                        } else if (pb == 'n') {
                            try parser.expectLiteral("null");
                        } else {
                            return parser.fail(error.TypeMismatch, parser.pos, "{} or null", try parser.peekKind());
                        }
                    } else {
                        try validateTyped(ftype, parser);
                    }
                    break;
                }
            }
            if (!found) {
                return parser.failDetail(error.InvalidEnumTag, key_pos, @typeName(T), .string, "Unknown union tag '{s}' for {s}.", .{ tag_tok.slice, @typeName(T) });
            }

            const end_b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "'}'", .eof);
            if (end_b == ',') {
                if (parser.options.allow_trailing_commas) {
                    parser.pos += 1;
                    if ((try parser.peekByte()) == '}') {
                        parser.pos += 1;
                        return;
                    }
                }
                return parser.failDetail(error.SyntaxError, parser.pos, "'}'", .object, "Tagged union {s} object must contain exactly one key.", .{@typeName(T)});
            }
            if (end_b != '}') return parser.fail(error.SyntaxError, parser.pos, "'}'", .unknown);
            parser.pos += 1;
        },
        .@"struct" => |s| {
            if (T == Value) {
                return parser.skipValue();
            }
            if (comptime arrayListElementType(T)) |E| {
                return validateDynamicArray(E, parser);
            }
            if (comptime stringMapValueType(T)) |V| {
                return validateStringMap(V, parser);
            }
            if (s.is_tuple) {
                const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "array", .eof);
                if (b != '[') return parser.fail(error.TypeMismatch, parser.pos, "array", try parser.peekKind());
                try parser.enterContainer();
                defer parser.leaveContainer();
                parser.pos += 1;

                inline for (s.field_types, 0..) |ftype, i| {
                    if (i > 0) {
                        const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "','", .eof);
                        if (sep == ']') return parser.failDetail(error.LengthMismatch, parser.pos, @typeName(T), .array, "Tuple expected {d} elements, found {d}.", .{ s.field_types.len, i });
                        if (sep != ',') return parser.fail(error.SyntaxError, parser.pos, "','", .unknown);
                        parser.pos += 1;
                    } else if ((try parser.peekByte()) == ']') {
                        return parser.failDetail(error.LengthMismatch, parser.pos, @typeName(T), .array, "Tuple expected {d} elements, found 0.", .{s.field_types.len});
                    }
                    parser.pushIndex(i);
                    defer parser.popPath();
                    try validateTyped(ftype, parser);
                }

                const end_b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "']'", .eof);
                if (end_b == ',') {
                    if (parser.options.allow_trailing_commas) {
                        parser.pos += 1;
                        if ((try parser.peekByte()) == ']') {
                            parser.pos += 1;
                            return;
                        }
                    }
                    return parser.failDetail(error.LengthMismatch, parser.pos, @typeName(T), .array, "Tuple expected {d} elements.", .{s.field_types.len});
                }
                if (end_b != ']') return parser.fail(error.SyntaxError, parser.pos, "']'", .unknown);
                parser.pos += 1;
                return;
            }
            return switch (parser.options.naming) {
                inline else => |strategy| validateStructWithStrategy(T, strategy, parser),
            };
        },
        .array => |arr| {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, @typeName(T), .eof);
            if (b == '"') {
                if (arr.child != u8) return parser.fail(error.TypeMismatch, parser.pos, "array", .string);
                const start = parser.pos;
                var stack_buf: [256]u8 = undefined;
                var empty_fba = std.heap.FixedBufferAllocator.init(&.{});
                const tok = parser.parseKeyTemp(empty_fba.allocator(), &stack_buf) catch |err| switch (err) {
                    error.OutOfMemory => return parser.fail(error.LengthMismatch, start, @typeName(T), .string),
                    else => |e2| return e2,
                };
                if (tok.slice.len != arr.len) {
                    return parser.failDetail(error.LengthMismatch, start, @typeName(T), .string, "Expected string of length {d}, found {d}.", .{ arr.len, tok.slice.len });
                }
                return;
            }
            if (b != '[') return parser.fail(error.TypeMismatch, parser.pos, "array", try parser.peekKind());
            try parser.enterContainer();
            defer parser.leaveContainer();
            parser.pos += 1;

            var count: usize = 0;
            if ((try parser.peekByte()) != ']') {
                while (true) {
                    if (count >= arr.len) {
                        return parser.failDetail(error.LengthMismatch, parser.pos, @typeName(T), .array, "Array has more than {d} elements.", .{arr.len});
                    }
                    parser.pushIndex(count);
                    defer parser.popPath();
                    try validateTyped(arr.child, parser);
                    count += 1;

                    const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "',' or ']'", .eof);
                    if (sep == ',') {
                        parser.pos += 1;
                        if (parser.options.allow_trailing_commas and (try parser.peekByte()) == ']') break;
                        continue;
                    }
                    if (sep == ']') break;
                    return parser.fail(error.SyntaxError, parser.pos, "',' or ']'", .unknown);
                }
            }
            if (count != arr.len) {
                return parser.failDetail(error.LengthMismatch, parser.pos, @typeName(T), .array, "Expected {d} array elements, found {d}.", .{ arr.len, count });
            }
            parser.pos += 1;
        },
        .vector => |vec| try validateTyped([vec.len]vec.child, parser),
        .pointer => |ptr| switch (ptr.size) {
            .one => try validateTyped(ptr.child, parser),
            .slice => {
                const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, @typeName(T), .eof);
                if (b == '"') {
                    if (ptr.child != u8) return parser.fail(error.TypeMismatch, parser.pos, "array", .string);
                    return parser.skipString();
                }
                return validateDynamicArray(ptr.child, parser);
            },
            else => @compileError("Cannot validate pointer type '" ++ @typeName(T) ++ "'."),
        },
        else => @compileError("Cannot validate unsupported type '" ++ @typeName(T) ++ "'."),
    }
}

fn validateDynamicArray(comptime E: type, parser: *Parser) ParseError!void {
    const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "array", .eof);
    if (b != '[') return parser.fail(error.TypeMismatch, parser.pos, "array", try parser.peekKind());

    try parser.enterContainer();
    defer parser.leaveContainer();
    parser.pos += 1;

    if ((try parser.peekByte()) != ']') {
        var idx: usize = 0;
        while (true) {
            parser.pushIndex(idx);
            defer parser.popPath();
            try validateTyped(E, parser);
            idx += 1;

            const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "',' or ']'", .eof);
            if (sep == ',') {
                parser.pos += 1;
                if (parser.options.allow_trailing_commas and (try parser.peekByte()) == ']') break;
                continue;
            }
            if (sep == ']') break;
            return parser.fail(error.SyntaxError, parser.pos, "',' or ']'", .unknown);
        }
    }
    parser.pos += 1;
}

fn validateStringMap(comptime V: type, parser: *Parser) ParseError!void {
    const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "object", .eof);
    if (b != '{') return parser.fail(error.TypeMismatch, parser.pos, "object", try parser.peekKind());

    try parser.enterContainer();
    defer parser.leaveContainer();
    parser.pos += 1;

    if ((try parser.peekByte()) != '}') {
        var key_stack_buf: [256]u8 = undefined;
        var empty_fba = std.heap.FixedBufferAllocator.init(&.{});
        while (true) {
            const nb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "object key", .eof);
            if (nb != '"') return parser.fail(error.SyntaxError, parser.pos, "object key string", try parser.peekKind());

            if (parser.parseKeyTemp(empty_fba.allocator(), &key_stack_buf)) |tok| {
                try parser.expectColon();
                parser.pushKey(tok.slice);
                defer parser.popPath();
                try validateTyped(V, parser);
            } else |err| switch (err) {
                error.OutOfMemory => {
                    try parser.skipString();
                    try parser.expectColon();
                    try validateTyped(V, parser);
                },
                else => |e2| return e2,
            }

            const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "',' or '}'", .eof);
            if (sep == ',') {
                parser.pos += 1;
                if (parser.options.allow_trailing_commas and (try parser.peekByte()) == '}') break;
                continue;
            }
            if (sep == '}') break;
            return parser.fail(error.SyntaxError, parser.pos, "',' or '}'", .unknown);
        }
    }
    parser.pos += 1;
}

fn validateStructWithStrategy(
    comptime T: type,
    comptime strategy: NamingStrategy,
    parser: *Parser,
) ParseError!void {
    comptime validateStructMeta(T);
    if (comptime namingConflictName(T, strategy)) |bad| {
        return parser.failDetail(error.DuplicateKey, parser.pos, @typeName(T), .object, "Conflicting field name '{s}' under naming strategy .{s}.", .{ bad, @tagName(strategy) });
    }

    const s = @typeInfo(T).@"struct";
    const obj_start = parser.pos;
    const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, obj_start, "object", .eof);
    if (b != '{') return parser.fail(error.TypeMismatch, obj_start, "object", try parser.peekKind());

    try parser.enterContainer();
    defer parser.leaveContainer();
    parser.pos += 1;

    var fields_seen: [s.field_names.len]bool = @splat(false);

    if ((try parser.peekByte()) != '}') {
        var key_stack_buf: [256]u8 = undefined;
        var empty_fba = std.heap.FixedBufferAllocator.init(&.{});
        while (true) {
            const key_pos = parser.pos;
            const nb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, key_pos, "object key", .eof);
            if (nb != '"') return parser.fail(error.SyntaxError, key_pos, "object key string", try parser.peekKind());

            const key_tok = parser.parseKeyTemp(empty_fba.allocator(), &key_stack_buf) catch |err| switch (err) {
                error.OutOfMemory => {
                    try parser.skipString();
                    try parser.expectColon();
                    if (parser.options.ignore_unknown_fields) {
                        try parser.skipValue();
                        const sep2 = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "',' or '}'", .eof);
                        if (sep2 == ',') {
                            parser.pos += 1;
                            if (parser.options.allow_trailing_commas and (try parser.peekByte()) == '}') break;
                            continue;
                        }
                        if (sep2 == '}') break;
                        return parser.fail(error.SyntaxError, parser.pos, "',' or '}'", .unknown);
                    }
                    return parser.fail(error.UnknownField, key_pos, @typeName(T), .object);
                },
                else => |e2| return e2,
            };
            const key = key_tok.slice;
            try parser.expectColon();

            parser.pushKey(key);
            defer parser.popPath();

            if (lookupFieldIndex(T, strategy, key)) |matched_idx| {
                inline for (s.field_types, 0..) |f_type, i| {
                    if (matched_idx == i) {
                        if (fields_seen[i]) {
                            switch (parser.options.duplicate_keys) {
                                .@"error" => return parser.failDetail(error.DuplicateKey, key_pos, null, .object, "Duplicate field '{s}'.", .{key}),
                                .use_first, .use_last => try validateTyped(f_type, parser),
                            }
                        } else {
                            try validateTyped(f_type, parser);
                            fields_seen[i] = true;
                        }
                        break;
                    }
                }
            } else {
                if (parser.options.ignore_unknown_fields) {
                    try parser.skipValue();
                } else {
                    return parser.failDetail(error.UnknownField, key_pos, @typeName(T), .object, "Unknown field '{s}' in {s}.", .{ key, @typeName(T) });
                }
            }

            const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "',' or '}'", .eof);
            if (sep == ',') {
                parser.pos += 1;
                if (parser.options.allow_trailing_commas and (try parser.peekByte()) == '}') break;
                continue;
            }
            if (sep == '}') break;
            return parser.fail(error.SyntaxError, parser.pos, "',' or '}'", .unknown);
        }
    }
    parser.pos += 1;

    inline for (s.field_names, s.field_types, s.field_attrs, 0..) |f_name, f_type, f_attrs, i| {
        if (f_attrs.@"comptime") {
            @compileError("comptime fields are not supported for deserialization: '" ++ @typeName(T) ++ "." ++ f_name ++ "'.");
        }
        if (!fields_seen[i]) {
            if (f_attrs.defaultValue(f_type) == null and @typeInfo(f_type) != .optional and f_type != void) {
                const meta = comptime getFieldMetaUnchecked(T, f_name, strategy);
                return parser.failDetail(error.MissingField, obj_start, meta.json_name, .object, "Missing required field '{s}' in {s}.", .{ meta.json_name, @typeName(T) });
            }
        }
    }
}

// -----------------------------------------------------------------------------
// Частичная десериализация и транзакционное обновление структур (`update`, `updateScalar`)
// -----------------------------------------------------------------------------

/// Клонирует `base` в новую арену и применяет частичный JSON-объект `source`.
///
/// Исходный `base` не изменяется и его память никогда не освобождается.
pub fn updateFromSlice(
    comptime T: type,
    allocator: Allocator,
    base: T,
    source: []const u8,
    options: ParseOptions,
) ParseError!Parsed(T) {
    var parser = try Parser.init(source, options);
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    var value = try cloneTypedIntoArena(T, arena.allocator(), base);
    try updateTyped(T, &value, &parser, arena.allocator());
    try parser.expectEnd();
    return .{
        .arena = arena,
        .value = value,
    };
}

/// Транзакционно обновляет скалярную структуру `*T` (не требующую heap-аллокаций).
/// При любой ошибке значение `*target` остаётся неизменным.
pub fn updateScalarFromSlice(
    target: anytype,
    source: []const u8,
    options: ParseOptions,
) ParseError!void {
    const Ptr = @TypeOf(target);
    const pinfo = @typeInfo(Ptr);
    if (pinfo != .pointer or pinfo.pointer.size != .one or pinfo.pointer.attrs.@"const") {
        @compileError("updateScalar expects a mutable single-item pointer *T.");
    }
    const T = pinfo.pointer.child;
    comptime {
        if (needsAllocation(T)) {
            @compileError("updateScalar only supports types without heap allocations; use json.update(T, allocator, base, source) or parsed.update(source) for '" ++ @typeName(T) ++ "'.");
        }
    }
    var parser = try Parser.init(source, options);
    var empty_fba = std.heap.FixedBufferAllocator.init(&.{});
    var tmp = target.*;
    try updateTyped(T, &tmp, &parser, empty_fba.allocator());
    try parser.expectEnd();
    target.* = tmp;
}

fn updateTyped(comptime T: type, target: *T, parser: *Parser, allocator: Allocator) ParseError!void {
    switch (@typeInfo(T)) {
        .@"struct" => |s| {
            if (T == Value or s.is_tuple or
                std.meta.hasFn(T, "jsonParse") or
                std.meta.hasFn(T, "jsonParseFromValue") or
                arrayListElementType(T) != null or
                stringMapValueType(T) != null)
            {
                target.* = try parseTyped(T, parser, allocator);
                return;
            }
            return switch (parser.options.naming) {
                inline else => |strategy| updateStructWithStrategy(T, strategy, target, parser, allocator),
            };
        },
        .optional => |opt| {
            const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, @typeName(T), .eof);
            if (b == 'n') {
                try parser.expectLiteral("null");
                target.* = null;
                return;
            }
            if (target.*) |*existing| {
                try updateTyped(opt.child, existing, parser, allocator);
            } else {
                target.* = try parseTyped(opt.child, parser, allocator);
            }
        },
        else => {
            target.* = try parseTyped(T, parser, allocator);
        },
    }
}

fn updateStructWithStrategy(
    comptime T: type,
    comptime strategy: NamingStrategy,
    target: *T,
    parser: *Parser,
    allocator: Allocator,
) ParseError!void {
    comptime validateStructMeta(T);
    if (comptime namingConflictName(T, strategy)) |bad| {
        return parser.failDetail(error.DuplicateKey, parser.pos, @typeName(T), .object, "Conflicting field name '{s}' under naming strategy .{s}.", .{ bad, @tagName(strategy) });
    }

    const s = @typeInfo(T).@"struct";
    const obj_start = parser.pos;
    const b = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, obj_start, "object", .eof);
    if (b != '{') return parser.fail(error.TypeMismatch, obj_start, "object", try parser.peekKind());

    try parser.enterContainer();
    defer parser.leaveContainer();
    parser.pos += 1;

    var fields_seen: [s.field_names.len]bool = @splat(false);

    if ((try parser.peekByte()) != '}') {
        var key_stack_buf: [256]u8 = undefined;
        while (true) {
            const key_pos = parser.pos;
            const nb = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, key_pos, "object key", .eof);
            if (nb != '"') return parser.fail(error.SyntaxError, key_pos, "object key string", try parser.peekKind());

            const key_tok = try parser.parseKeyTemp(allocator, &key_stack_buf);
            defer if (key_tok.allocated) allocator.free(key_tok.slice);
            const key = key_tok.slice;
            try parser.expectColon();

            parser.pushKey(key);
            defer parser.popPath();

            if (lookupFieldIndex(T, strategy, key)) |matched_idx| {
                inline for (s.field_names, s.field_types, 0..) |f_name, f_type, i| {
                    if (matched_idx == i) {
                        if (fields_seen[i]) {
                            switch (parser.options.duplicate_keys) {
                                .@"error" => return parser.failDetail(error.DuplicateKey, key_pos, null, .object, "Duplicate field '{s}'.", .{key}),
                                .use_first => {
                                    var discard: f_type = @field(target.*, f_name);
                                    try updateTyped(f_type, &discard, parser, allocator);
                                },
                                .use_last => {
                                    try updateTyped(f_type, &@field(target.*, f_name), parser, allocator);
                                },
                            }
                        } else {
                            try updateTyped(f_type, &@field(target.*, f_name), parser, allocator);
                            fields_seen[i] = true;
                        }
                        break;
                    }
                }
            } else {
                if (parser.options.ignore_unknown_fields) {
                    try parser.skipValue();
                } else {
                    return parser.failDetail(error.UnknownField, key_pos, @typeName(T), .object, "Unknown field '{s}' in {s}.", .{ key, @typeName(T) });
                }
            }

            const sep = try parser.peekByte() orelse return parser.fail(error.UnexpectedEof, parser.pos, "',' or '}'", .eof);
            if (sep == ',') {
                parser.pos += 1;
                if (parser.options.allow_trailing_commas and (try parser.peekByte()) == '}') break;
                continue;
            }
            if (sep == '}') break;
            return parser.fail(error.SyntaxError, parser.pos, "',' or '}'", .unknown);
        }
    }
    parser.pos += 1;
}

// -----------------------------------------------------------------------------
// Десериализация из динамического Value
// -----------------------------------------------------------------------------

/// Преобразует динамический `Value` в владеющий `Parsed(T)`.
pub fn parseFromValue(
    comptime T: type,
    allocator: Allocator,
    source: Value,
    options: ParseOptions,
) ParseError!Parsed(T) {
    if (options.diagnostics) |d| {
        d.reset();
        d.source_name = options.source_name;
    }
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    var tracker: diag_mod.PathTracker = .{};
    const value = try parseTypedFromValueDiag(T, arena.allocator(), source, options, &tracker);
    return .{
        .arena = arena,
        .value = value,
    };
}

/// Преобразует `Value` в тип `T` с выделением строк и контейнеров в `allocator`.
pub fn parseTypedFromValue(
    comptime T: type,
    allocator: Allocator,
    source: Value,
    options: ParseOptions,
) ParseError!T {
    var tracker: diag_mod.PathTracker = .{};
    return parseTypedFromValueDiag(T, allocator, source, options, &tracker);
}

fn diagFromValue(
    options: ParseOptions,
    tracker: *const diag_mod.PathTracker,
    err: ParseError,
    expected: ?[]const u8,
    actual: Value,
) ParseError {
    if (options.diagnostics) |d| {
        d.error_kind = ErrorKind.fromError(err);
        d.source_name = options.source_name;
        d.expected_type = expected;
        d.actual_kind = actual.getType().toValueKind();
        d.path_len = tracker.writeToBuf(&d.path_buf);
    }
    return err;
}

fn parseTypedFromValueDiag(
    comptime T: type,
    allocator: Allocator,
    source: Value,
    options: ParseOptions,
    tracker: *diag_mod.PathTracker,
) ParseError!T {
    switch (@typeInfo(T)) {
        .bool => return switch (source) {
            .bool => |b| b,
            else => diagFromValue(options, tracker, error.TypeMismatch, "bool", source),
        },
        .null => return switch (source) {
            .null => null,
            else => diagFromValue(options, tracker, error.TypeMismatch, "null", source),
        },
        .void => return switch (source) {
            .null => {},
            .object => |o| if (o.count() == 0) {} else diagFromValue(options, tracker, error.TypeMismatch, "{}", source),
            else => diagFromValue(options, tracker, error.TypeMismatch, "null or {}", source),
        },
        .int, .comptime_int => return source.asInt(T) catch |err| switch (err) {
            error.Overflow => diagFromValue(options, tracker, error.Overflow, @typeName(T), source),
            error.InvalidNumber => diagFromValue(options, tracker, error.InvalidNumber, @typeName(T), source),
            else => diagFromValue(options, tracker, error.TypeMismatch, @typeName(T), source),
        },
        .float, .comptime_float => return source.asFloat(T) catch |err| switch (err) {
            error.Overflow => diagFromValue(options, tracker, error.Overflow, @typeName(T), source),
            error.InvalidNumber => diagFromValue(options, tracker, error.InvalidNumber, @typeName(T), source),
            else => diagFromValue(options, tracker, error.TypeMismatch, @typeName(T), source),
        },
        .optional => |opt| return switch (source) {
            .null => null,
            else => try parseTypedFromValueDiag(opt.child, allocator, source, options, tracker),
        },
        .@"enum" => |e| {
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                return T.jsonParseFromValue(allocator, source, options);
            }
            return switch (source) {
                .string => |s| std.meta.stringToEnum(T, s) orelse diagFromValue(options, tracker, error.InvalidEnumTag, @typeName(T), source),
                .integer, .float, .number_string => blk: {
                    const n = source.asInt(e.tag_type) catch break :blk diagFromValue(options, tracker, error.InvalidEnumTag, @typeName(T), source);
                    if (e.mode == .nonexhaustive) break :blk @fromBackingInt(n);
                    break :blk std.enums.fromInt(T, n) orelse diagFromValue(options, tracker, error.InvalidEnumTag, @typeName(T), source);
                },
                else => diagFromValue(options, tracker, error.TypeMismatch, @typeName(T), source),
            };
        },
        .@"union" => |u| {
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                return T.jsonParseFromValue(allocator, source, options);
            }
            if (u.tag_type == null) @compileError("Cannot deserialize untagged union '" ++ @typeName(T) ++ "'.");
            if (source != .object) return diagFromValue(options, tracker, error.TypeMismatch, "object", source);
            if (source.object.count() != 1) return diagFromValue(options, tracker, error.SyntaxError, @typeName(T), source);

            var it = source.object.iterator();
            const kv = it.next().?;
            tracker.pushKey(kv.key_ptr.*);
            defer tracker.pop();

            inline for (u.field_names, u.field_types) |fname, ftype| {
                if (std.mem.eql(u8, fname, kv.key_ptr.*)) {
                    if (ftype == void) {
                        switch (kv.value_ptr.*) {
                            .null => return @unionInit(T, fname, {}),
                            .object => |o| if (o.count() == 0) return @unionInit(T, fname, {}) else return diagFromValue(options, tracker, error.TypeMismatch, "{}", kv.value_ptr.*),
                            else => return diagFromValue(options, tracker, error.TypeMismatch, "{} or null", kv.value_ptr.*),
                        }
                    }
                    return @unionInit(T, fname, try parseTypedFromValueDiag(ftype, allocator, kv.value_ptr.*, options, tracker));
                }
            }
            return diagFromValue(options, tracker, error.InvalidEnumTag, @typeName(T), source);
        },
        .@"struct" => |s| {
            if (T == Value) return try source.clone(allocator);
            if (std.meta.hasFn(T, "jsonParseFromValue")) {
                return T.jsonParseFromValue(allocator, source, options);
            }
            if (comptime arrayListElementType(T)) |E| {
                if (source != .array) return diagFromValue(options, tracker, error.TypeMismatch, "array", source);
                var list: T = .empty;
                try list.ensureTotalCapacity(allocator, source.array.items.len);
                for (source.array.items, 0..) |item, idx| {
                    tracker.pushIndex(idx);
                    defer tracker.pop();
                    list.appendAssumeCapacity(try parseTypedFromValueDiag(E, allocator, item, options, tracker));
                }
                return list;
            }
            if (comptime managedArrayListElementType(T)) |_| {
                @compileError("Cannot deserialize into managed std.array_list.Managed; use unmanaged std.ArrayList instead.");
            }
            if (comptime stringMapValueType(T)) |V| {
                if (source != .object) return diagFromValue(options, tracker, error.TypeMismatch, "object", source);
                var map: T = .empty;
                var it = source.object.iterator();
                while (it.next()) |entry| {
                    tracker.pushKey(entry.key_ptr.*);
                    defer tracker.pop();
                    const k = try allocator.dupe(u8, entry.key_ptr.*);
                    const v = try parseTypedFromValueDiag(V, allocator, entry.value_ptr.*, options, tracker);
                    try map.put(allocator, k, v);
                }
                return map;
            }
            if (comptime managedStringMapValueType(T)) |_| {
                @compileError("Cannot deserialize into managed std.StringHashMap; use std.StringHashMapUnmanaged or std.StringArrayHashMapUnmanaged instead.");
            }
            if (s.is_tuple) {
                if (source != .array) return diagFromValue(options, tracker, error.TypeMismatch, "array", source);
                if (source.array.items.len != s.field_types.len) return diagFromValue(options, tracker, error.LengthMismatch, @typeName(T), source);
                var result: T = undefined;
                inline for (s.field_types, 0..) |ftype, i| {
                    tracker.pushIndex(i);
                    defer tracker.pop();
                    result[i] = try parseTypedFromValueDiag(ftype, allocator, source.array.items[i], options, tracker);
                }
                return result;
            }

            return switch (options.naming) {
                inline else => |strategy| parseStructFromValueWithStrategy(T, strategy, allocator, source, options, tracker),
            };
        },
        .array => |arr| {
            switch (source) {
                .string => |str| {
                    if (arr.child != u8) return diagFromValue(options, tracker, error.TypeMismatch, "array", source);
                    if (str.len != arr.len) return diagFromValue(options, tracker, error.LengthMismatch, @typeName(T), source);
                    var out: T = undefined;
                    @memcpy(&out, str);
                    return out;
                },
                .array => |a| {
                    if (a.items.len != arr.len) return diagFromValue(options, tracker, error.LengthMismatch, @typeName(T), source);
                    var out: T = undefined;
                    for (a.items, &out, 0..) |item, *dst, idx| {
                        tracker.pushIndex(idx);
                        defer tracker.pop();
                        dst.* = try parseTypedFromValueDiag(arr.child, allocator, item, options, tracker);
                    }
                    return out;
                },
                else => return diagFromValue(options, tracker, error.TypeMismatch, "array", source),
            }
        },
        .vector => |vec| return try parseTypedFromValueDiag([vec.len]vec.child, allocator, source, options, tracker),
        .pointer => |ptr| switch (ptr.size) {
            .one => {
                const res = try allocator.create(ptr.child);
                res.* = try parseTypedFromValueDiag(ptr.child, allocator, source, options, tracker);
                return res;
            },
            .slice => switch (source) {
                .string => |str| {
                    if (ptr.child != u8) return diagFromValue(options, tracker, error.TypeMismatch, "array", source);
                    if (ptr.sentinel()) |sentinel| {
                        const copy = try allocator.allocSentinel(u8, str.len, sentinel);
                        @memcpy(copy, str);
                        return copy;
                    }
                    return try allocator.dupe(u8, str);
                },
                .array => |a| {
                    if (ptr.sentinel()) |sentinel| {
                        const out = try allocator.allocSentinel(ptr.child, a.items.len, sentinel);
                        for (a.items, out, 0..) |item, *dst, idx| {
                            tracker.pushIndex(idx);
                            defer tracker.pop();
                            dst.* = try parseTypedFromValueDiag(ptr.child, allocator, item, options, tracker);
                        }
                        return out;
                    }
                    const out = try allocator.alloc(ptr.child, a.items.len);
                    for (a.items, out, 0..) |item, *dst, idx| {
                        tracker.pushIndex(idx);
                        defer tracker.pop();
                        dst.* = try parseTypedFromValueDiag(ptr.child, allocator, item, options, tracker);
                    }
                    return out;
                },
                else => return diagFromValue(options, tracker, error.TypeMismatch, "array", source),
            },
            else => @compileError("Cannot deserialize into pointer type '" ++ @typeName(T) ++ "'."),
        },
        else => @compileError("Cannot deserialize unsupported type '" ++ @typeName(T) ++ "'."),
    }
}

fn parseStructFromValueWithStrategy(
    comptime T: type,
    comptime strategy: NamingStrategy,
    allocator: Allocator,
    source: Value,
    options: ParseOptions,
    tracker: *diag_mod.PathTracker,
) ParseError!T {
    comptime validateStructMeta(T);
    if (comptime namingConflictName(T, strategy) != null) {
        return diagFromValue(options, tracker, error.DuplicateKey, @typeName(T), source);
    }
    const s = @typeInfo(T).@"struct";
    if (source != .object) return diagFromValue(options, tracker, error.TypeMismatch, "object", source);

    var result: T = undefined;
    var fields_seen: [s.field_names.len]bool = @splat(false);

    var it = source.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        tracker.pushKey(key);
        defer tracker.pop();

        if (lookupFieldIndex(T, strategy, key)) |matched_idx| {
            inline for (s.field_names, s.field_types, 0..) |f_name, f_type, i| {
                if (matched_idx == i) {
                    @field(result, f_name) = try parseTypedFromValueDiag(f_type, allocator, entry.value_ptr.*, options, tracker);
                    fields_seen[i] = true;
                    break;
                }
            }
        } else if (!options.ignore_unknown_fields) {
            return diagFromValue(options, tracker, error.UnknownField, @typeName(T), source);
        }
    }

    inline for (s.field_names, s.field_types, s.field_attrs, 0..) |f_name, f_type, f_attrs, i| {
        if (f_attrs.@"comptime") {
            @compileError("comptime fields are not supported for deserialization: '" ++ @typeName(T) ++ "." ++ f_name ++ "'.");
        }
        if (!fields_seen[i]) {
            if (f_attrs.defaultValue(f_type)) |default| {
                @field(result, f_name) = default;
            } else if (@typeInfo(f_type) == .optional) {
                @field(result, f_name) = null;
            } else if (f_type == void) {
                @field(result, f_name) = {};
            } else {
                const meta = comptime getFieldMetaUnchecked(T, f_name, strategy);
                return diagFromValue(options, tracker, error.MissingField, meta.json_name, source);
            }
        }
    }
    return result;
}

// -----------------------------------------------------------------------------
// Типизированная сериализация
// -----------------------------------------------------------------------------

/// Сериализует любое поддерживаемое значение Zig через `jw` (`*serializer.Writer`).
pub fn stringifyTyped(jw: anytype, v: anytype) StringifyError!void {
    const T = @TypeOf(v);
    switch (@typeInfo(T)) {
        .null, .void => try jw.writeNull(),
        .bool => try jw.writeBool(v),
        .int, .comptime_int => try jw.writeInt(v),
        .float, .comptime_float => try jw.writeFloat(v),
        .optional => {
            if (v) |payload| {
                try stringifyTyped(jw, payload);
            } else {
                try jw.writeNull();
            }
        },
        .@"enum" => |e| {
            if (std.meta.hasFn(T, "jsonStringify")) {
                return v.jsonStringify(jw);
            }
            if (jw.options.enum_format == .integer) {
                return jw.writeInt(@backingInt(v));
            }
            if (e.mode == .nonexhaustive) {
                inline for (e.field_names) |fname| {
                    if (v == @field(T, fname)) {
                        return jw.writeString(fname);
                    }
                }
                return jw.writeInt(@backingInt(v));
            }
            return jw.writeString(@tagName(v));
        },
        .enum_literal => return jw.writeString(@tagName(v)),
        .error_set => return jw.writeString(@errorName(v)),
        .@"union" => |u| {
            if (std.meta.hasFn(T, "jsonStringify")) {
                return v.jsonStringify(jw);
            }
            const Tag = u.tag_type orelse @compileError("Cannot serialize untagged union '" ++ @typeName(T) ++ "'.");
            try jw.beginObject();
            inline for (u.field_names, u.field_types) |fname, ftype| {
                if (v == @field(Tag, fname)) {
                    try jw.objectField(fname);
                    if (ftype == void) {
                        try jw.beginObject();
                        try jw.endObject();
                    } else {
                        try stringifyTyped(jw, @field(v, fname));
                    }
                    break;
                }
            }
            try jw.endObject();
        },
        .@"struct" => |s| {
            if (std.meta.hasFn(T, "jsonStringify")) {
                return v.jsonStringify(jw);
            }
            if (comptime arrayListElementType(T) != null or managedArrayListElementType(T) != null) {
                try jw.beginArray();
                for (v.items) |item| {
                    try stringifyTyped(jw, item);
                }
                try jw.endArray();
                return;
            }
            if (comptime stringMapValueType(T) != null or managedStringMapValueType(T) != null) {
                try writeStringMap(jw, v);
                return;
            }
            if (s.is_tuple) {
                try jw.beginArray();
                inline for (s.field_names) |fname| {
                    try stringifyTyped(jw, @field(v, fname));
                }
                try jw.endArray();
                return;
            }
            comptime validateStructMeta(T);
            try jw.beginObject();
            switch (jw.options.naming) {
                inline else => |strategy| {
                    if (comptime namingConflictName(T, strategy)) |bad| {
                        @compileError("Conflicting JSON field name '" ++ bad ++ "' in struct '" ++ @typeName(T) ++ "' under naming strategy ." ++ @tagName(strategy) ++ ".");
                    }
                    if (jw.options.sort_keys) {
                        const order = comptime sortedFieldIndices(T, strategy);
                        inline for (order) |idx| {
                            try writeStructField(T, strategy, jw, v, s.field_names[idx], s.field_types[idx], s.field_attrs[idx]);
                        }
                    } else {
                        inline for (s.field_names, s.field_types, s.field_attrs) |fname, ftype, fattrs| {
                            try writeStructField(T, strategy, jw, v, fname, ftype, fattrs);
                        }
                    }
                },
            }
            try jw.endObject();
        },
        .array => |arr| {
            if (arr.child == u8 and !jw.options.emit_strings_as_arrays) {
                return jw.writeString(&v);
            }
            try jw.beginArray();
            for (v) |item| {
                try stringifyTyped(jw, item);
            }
            try jw.endArray();
        },
        .vector => |vec| {
            const as_arr: [vec.len]vec.child = v;
            return stringifyTyped(jw, as_arr);
        },
        .pointer => |ptr| switch (ptr.size) {
            .one => switch (@typeInfo(ptr.child)) {
                .array => |arr| {
                    const Slice = []const arr.child;
                    return stringifyTyped(jw, @as(Slice, v));
                },
                else => return stringifyTyped(jw, v.*),
            },
            .slice => {
                if (ptr.child == u8 and !jw.options.emit_strings_as_arrays) {
                    return jw.writeString(v);
                }
                try jw.beginArray();
                for (v) |item| {
                    try stringifyTyped(jw, item);
                }
                try jw.endArray();
            },
            .many => {
                if (ptr.sentinel() == null) {
                    @compileError("Cannot serialize non-sentinel many-pointer '" ++ @typeName(T) ++ "'.");
                }
                const slice = std.mem.span(v);
                if (ptr.child == u8 and !jw.options.emit_strings_as_arrays) {
                    return jw.writeString(slice);
                }
                try jw.beginArray();
                for (slice) |item| {
                    try stringifyTyped(jw, item);
                }
                try jw.endArray();
            },
            else => @compileError("Cannot serialize pointer type '" ++ @typeName(T) ++ "'."),
        },
        else => @compileError("Cannot serialize unsupported type '" ++ @typeName(T) ++ "'."),
    }
}

fn writeStructField(
    comptime T: type,
    comptime strategy: NamingStrategy,
    jw: anytype,
    v: T,
    comptime fname: []const u8,
    comptime ftype: type,
    comptime fattrs: anytype,
) StringifyError!void {
    if (ftype == void) return;
    const meta = comptime getFieldMetaUnchecked(T, fname, strategy);
    if (meta.skip or meta.skip_serialize) return;

    const fval = @field(v, fname);
    if (@typeInfo(ftype) == .optional and (jw.options.skip_null or meta.skip_null)) {
        if (fval == null) return;
    }
    if (jw.options.skip_default or meta.skip_default) {
        if (comptime fattrs.defaultValue(ftype)) |def| {
            if (eqlTyped(ftype, fval, def)) return;
        }
    }

    try jw.objectField(meta.json_name);
    try stringifyTyped(jw, fval);
}

fn writeStringMap(jw: anytype, map: anytype) StringifyError!void {
    try jw.beginObject();
    const count = map.count();
    if (jw.options.sort_keys and count > 1) {
        if (count <= 64) {
            var stack_keys: [64][]const u8 = undefined;
            const keys = stack_keys[0..count];
            var i: usize = 0;
            var kit = map.iterator();
            while (kit.next()) |entry| {
                keys[i] = entry.key_ptr.*;
                i += 1;
            }
            sortStringSlice(keys);
            for (keys) |k| {
                try jw.objectField(k);
                try stringifyTyped(jw, map.get(k).?);
            }
        } else if (jw.allocator) |gpa| {
            const keys = try gpa.alloc([]const u8, count);
            defer gpa.free(keys);
            var i: usize = 0;
            var kit = map.iterator();
            while (kit.next()) |entry| {
                keys[i] = entry.key_ptr.*;
                i += 1;
            }
            sortStringSlice(keys);
            for (keys) |k| {
                try jw.objectField(k);
                try stringifyTyped(jw, map.get(k).?);
            }
        } else {
            // Безаллокационный резервный проход O(N^2) для больших словарей без аллокатора.
            var prev: ?[]const u8 = null;
            var emitted: usize = 0;
            while (emitted < count) : (emitted += 1) {
                var best: ?[]const u8 = null;
                var kit = map.iterator();
                while (kit.next()) |entry| {
                    const k = entry.key_ptr.*;
                    if (prev) |p| {
                        if (std.mem.order(u8, k, p) != .gt) continue;
                    }
                    if (best == null or std.mem.order(u8, k, best.?) == .lt) {
                        best = k;
                    }
                }
                const chosen = best orelse break;
                try jw.objectField(chosen);
                try stringifyTyped(jw, map.get(chosen).?);
                prev = chosen;
            }
        }
    } else {
        var it = map.iterator();
        while (it.next()) |entry| {
            try jw.objectField(entry.key_ptr.*);
            try stringifyTyped(jw, entry.value_ptr.*);
        }
    }
    try jw.endObject();
}

fn sortStringSlice(keys: [][]const u8) void {
    std.mem.sortUnstable([]const u8, keys, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.lessThan);
}

// -----------------------------------------------------------------------------
// Глубокое клонирование в арену (для loadOrDefault / loadOrCreate / update / detach)
// -----------------------------------------------------------------------------

/// Глубоко клонирует типизированное значение `value` в `allocator` (обычно арену `Parsed(T)`).
pub fn cloneTypedIntoArena(comptime T: type, allocator: Allocator, value: T) Allocator.Error!T {
    switch (@typeInfo(T)) {
        .bool, .null, .void, .int, .comptime_int, .float, .comptime_float, .@"enum", .vector => return value,
        .optional => |opt| {
            if (value) |payload| {
                return try cloneTypedIntoArena(opt.child, allocator, payload);
            }
            return null;
        },
        .array => |arr| {
            var out: T = undefined;
            for (value, &out) |item, *dst| {
                dst.* = try cloneTypedIntoArena(arr.child, allocator, item);
            }
            return out;
        },
        .pointer => |ptr| switch (ptr.size) {
            .one => {
                const copy = try allocator.create(ptr.child);
                copy.* = try cloneTypedIntoArena(ptr.child, allocator, value.*);
                return copy;
            },
            .slice => {
                if (ptr.child == u8) {
                    if (ptr.sentinel()) |s| {
                        const copy = try allocator.allocSentinel(u8, value.len, s);
                        @memcpy(copy, value);
                        return copy;
                    }
                    return try allocator.dupe(u8, value);
                }
                if (ptr.sentinel()) |s| {
                    const copy = try allocator.allocSentinel(ptr.child, value.len, s);
                    for (value, copy) |item, *dst| {
                        dst.* = try cloneTypedIntoArena(ptr.child, allocator, item);
                    }
                    return copy;
                }
                const copy = try allocator.alloc(ptr.child, value.len);
                for (value, copy) |item, *dst| {
                    dst.* = try cloneTypedIntoArena(ptr.child, allocator, item);
                }
                return copy;
            },
            else => return value,
        },
        .@"struct" => |s| {
            if (T == Value) return try value.clone(allocator);
            if (comptime arrayListElementType(T)) |E| {
                var list: T = .empty;
                try list.ensureTotalCapacity(allocator, value.items.len);
                for (value.items) |item| {
                    list.appendAssumeCapacity(try cloneTypedIntoArena(E, allocator, item));
                }
                return list;
            }
            if (comptime stringMapValueType(T)) |V| {
                var map: T = .empty;
                var it = value.iterator();
                while (it.next()) |entry| {
                    const k = try allocator.dupe(u8, entry.key_ptr.*);
                    const v = try cloneTypedIntoArena(V, allocator, entry.value_ptr.*);
                    try map.put(allocator, k, v);
                }
                return map;
            }
            var out: T = undefined;
            inline for (s.field_names, s.field_types) |fname, ftype| {
                @field(out, fname) = try cloneTypedIntoArena(ftype, allocator, @field(value, fname));
            }
            return out;
        },
        .@"union" => |u| {
            if (u.tag_type) |Tag| {
                inline for (u.field_names, u.field_types) |fname, ftype| {
                    if (value == @field(Tag, fname)) {
                        return @unionInit(T, fname, try cloneTypedIntoArena(ftype, allocator, @field(value, fname)));
                    }
                }
            }
            return value;
        },
        else => return value,
    }
}
