//! Реализация стандартов RFC 6901 (JSON Pointer), RFC 6902 (JSON Patch),
//! генерации патча (`diff`) и RFC 7396 (JSON Merge Patch).
//!
//! Этот модуль намеренно отделён от синтаксиса путей `path.zig` (`server.host`, `users[0].name`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const diag_mod = @import("diagnostics.zig");
const value_mod = @import("value.zig");

pub const PointerError = diag_mod.PointerError;
pub const PatchError = diag_mod.PatchError;
pub const PatchDiagnostics = diag_mod.PatchDiagnostics;
pub const Value = value_mod.Value;
pub const Document = value_mod.Document;
pub const Array = value_mod.Array;
pub const Object = value_mod.Object;

/// Итератор по токенам RFC 6901 JSON Pointer (`""`, `"/foo/bar"`, `"/a~1b/c~0d/0"`).
///
/// Выполняет декодирование `~1 -> /` и `~0 -> ~` за один проход.
pub const PointerIterator = struct {
    pointer: []const u8,
    pos: usize = 0,
    started: bool = false,
    stack_buf: [256]u8 = undefined,

    pub const Token = struct {
        slice: []const u8,
        allocated: bool = false,

        pub fn deinit(self: Token, allocator: Allocator) void {
            if (self.allocated) allocator.free(self.slice);
        }
    };

    /// Создаёт итератор и проверяет, что непустой pointer начинается с `'/'`.
    pub fn init(pointer: []const u8) PointerError!PointerIterator {
        if (pointer.len > 0 and pointer[0] != '/') {
            return error.InvalidPointer;
        }
        return .{ .pointer = pointer };
    }

    /// Возвращает следующий декодированный токен или `null`, когда pointer завершён.
    pub fn next(self: *PointerIterator, allocator: ?Allocator) (PointerError || Allocator.Error)!?Token {
        return self.nextInto(&self.stack_buf, allocator);
    }

    /// Возвращает следующий декодированный токен, используя переданный буфер `scratch`
    /// для избежания перезаписи предыдущего токена.
    pub fn nextInto(self: *PointerIterator, scratch: []u8, allocator: ?Allocator) (PointerError || Allocator.Error)!?Token {
        const p = self.pointer;
        if (p.len == 0) return null;
        if (self.pos >= p.len) return null;
        std.debug.assert(p[self.pos] == '/');
        self.pos += 1;
        const start = self.pos;
        var has_tilde = false;
        while (self.pos < p.len and p[self.pos] != '/') : (self.pos += 1) {
            if (p[self.pos] == '~') has_tilde = true;
        }
        const raw = p[start..self.pos];
        if (!has_tilde) {
            return .{ .slice = raw, .allocated = false };
        }
        const decoded_len = try unescapeIntoBuf(raw, scratch);
        if (decoded_len) |len| {
            return .{ .slice = scratch[0..len], .allocated = false };
        }
        const gpa = allocator orelse return error.InvalidPointer;
        return .{ .slice = try unescapeAlloc(gpa, raw), .allocated = true };
    }

    /// Безаллокационный вариант `next` для чтения по коротким путям.
    pub fn nextNoAlloc(self: *PointerIterator) PointerError!?[]const u8 {
        return self.nextNoAllocInto(&self.stack_buf);
    }

    /// Безаллокационный вариант `nextInto` с пользовательским буфером `scratch`.
    pub fn nextNoAllocInto(self: *PointerIterator, scratch: []u8) PointerError!?[]const u8 {
        const tok = self.nextInto(scratch, null) catch |err| switch (err) {
            error.OutOfMemory => unreachable,
            else => |e| return e,
        };
        return if (tok) |t| t.slice else null;
    }
};

/// Строгое преобразование токена JSON Pointer в индекс массива по RFC 6901:
/// `"0"` либо `[1-9][0-9]*` (ведущие нули вроде `"01"` отклоняются).
pub fn parseArrayIndex(token: []const u8) PointerError!usize {
    if (token.len == 0) return error.InvalidPointer;
    if (token.len > 1 and token[0] == '0') return error.InvalidPointer;
    for (token) |c| {
        if (c < '0' or c > '9') return error.InvalidPointer;
    }
    return std.fmt.parseInt(usize, token, 10) catch return error.IndexOutOfBounds;
}

/// Декодирует `~1` -> `/` и `~0` -> `~` за один проход в буфер `dst`.
/// Возвращает `null`, если `dst` слишком мал.
fn unescapeIntoBuf(raw: []const u8, dst: []u8) PointerError!?usize {
    var i: usize = 0;
    var out: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '~') {
            if (i + 1 >= raw.len) return error.InvalidPointer;
            const ch: u8 = switch (raw[i + 1]) {
                '0' => '~',
                '1' => '/',
                else => return error.InvalidPointer,
            };
            if (out >= dst.len) return null;
            dst[out] = ch;
            out += 1;
            i += 2;
        } else {
            if (out >= dst.len) return null;
            dst[out] = raw[i];
            out += 1;
            i += 1;
        }
    }
    return out;
}

fn unescapeAlloc(allocator: Allocator, raw: []const u8) (PointerError || Allocator.Error)![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '~') {
            if (i + 1 >= raw.len) return error.InvalidPointer;
            const ch: u8 = switch (raw[i + 1]) {
                '0' => '~',
                '1' => '/',
                else => return error.InvalidPointer,
            };
            try list.append(allocator, ch);
            i += 2;
        } else {
            try list.append(allocator, raw[i]);
            i += 1;
        }
    }
    return list.toOwnedSlice(allocator);
}

/// Экранирует один токен для использования в RFC 6901 JSON Pointer (`~` -> `~0`, `/` -> `~1`).
pub fn writeEscapedPointerToken(out: *std.Io.Writer, token: []const u8) std.Io.Writer.Error!void {
    for (token) |c| {
        switch (c) {
            '~' => try out.writeAll("~0"),
            '/' => try out.writeAll("~1"),
            else => try out.writeByte(c),
        }
    }
}

/// Возвращает экранированную копию токена для RFC 6901 JSON Pointer.
/// Вызывающий код освобождает результат через `allocator.free`.
pub fn escapePointerToken(allocator: Allocator, token: []const u8) Allocator.Error![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    writeEscapedPointerToken(&aw.writer, token) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// Возвращает неизменяемый указатель на значение по RFC 6901 JSON Pointer.
pub fn getPointerConst(root: *const Value, ptr_str: []const u8) PointerError!*const Value {
    var it = try PointerIterator.init(ptr_str);
    var cur = root;
    while (try it.nextNoAlloc()) |tok| {
        switch (cur.*) {
            .object => |*obj| {
                cur = obj.getPtr(tok) orelse return error.KeyNotFound;
            },
            .array => |*arr| {
                const idx = try parseArrayIndex(tok);
                if (idx >= arr.items.len) return error.IndexOutOfBounds;
                cur = &arr.items[idx];
            },
            else => return error.NotAnObject,
        }
    }
    return cur;
}

/// Возвращает изменяемый указатель на значение по RFC 6901 JSON Pointer.
pub fn getPointerMut(root: *Value, ptr_str: []const u8) PointerError!*Value {
    var it = try PointerIterator.init(ptr_str);
    var cur = root;
    while (try it.nextNoAlloc()) |tok| {
        switch (cur.*) {
            .object => |*obj| {
                cur = obj.getPtr(tok) orelse return error.KeyNotFound;
            },
            .array => |*arr| {
                const idx = try parseArrayIndex(tok);
                if (idx >= arr.items.len) return error.IndexOutOfBounds;
                cur = &arr.items[idx];
            },
            else => return error.NotAnObject,
        }
    }
    return cur;
}

/// Проверяет, является ли `candidate` строгим потомком пути `parent` (для запрета `move` в поддерево).
fn isDescendantPointer(parent: []const u8, candidate: []const u8) bool {
    if (parent.len == 0) {
        return candidate.len > 0;
    }
    if (candidate.len <= parent.len) return false;
    return std.mem.startsWith(u8, candidate, parent) and candidate[parent.len] == '/';
}

/// Разбирает непустой RFC 6901 pointer на родительский контейнер и последний токен.
fn resolveParent(arena: Allocator, root: *Value, ptr_str: []const u8) PatchError!struct {
    parent: *Value,
    last_token: []const u8,
} {
    var it = try PointerIterator.init(ptr_str);
    var bufs: [2][256]u8 = undefined;
    var slot: usize = 0;
    var cur = root;
    var prev_opt = (try it.nextInto(&bufs[slot], arena)) orelse return error.InvalidPointer;
    defer prev_opt.deinit(arena);

    while (true) {
        const next_slot = 1 - slot;
        const next_tok = (try it.nextInto(&bufs[next_slot], arena)) orelse break;
        switch (cur.*) {
            .object => |*obj| {
                cur = obj.getPtr(prev_opt.slice) orelse {
                    next_tok.deinit(arena);
                    return error.KeyNotFound;
                };
            },
            .array => |*arr| {
                const idx = parseArrayIndex(prev_opt.slice) catch |err| {
                    next_tok.deinit(arena);
                    return err;
                };
                if (idx >= arr.items.len) {
                    next_tok.deinit(arena);
                    return error.IndexOutOfBounds;
                }
                cur = &arr.items[idx];
            },
            else => {
                next_tok.deinit(arena);
                return error.NotAnObject;
            },
        }
        prev_opt.deinit(arena);
        prev_opt = next_tok;
        slot = next_slot;
    }

    const last_copy = try arena.dupe(u8, prev_opt.slice);
    return .{ .parent = cur, .last_token = last_copy };
}

fn addAtPointer(arena: Allocator, root: *Value, ptr_str: []const u8, val: Value) PatchError!void {
    if (ptr_str.len == 0) {
        root.* = try val.clone(arena);
        return;
    }
    const rp = try resolveParent(arena, root, ptr_str);
    const cloned = try val.clone(arena);
    switch (rp.parent.*) {
        .object => |*obj| {
            if (obj.getPtr(rp.last_token)) |existing| {
                existing.* = cloned;
            } else {
                try obj.put(arena, rp.last_token, cloned);
            }
        },
        .array => |*arr| {
            if (std.mem.eql(u8, rp.last_token, "-")) {
                try arr.append(arena, cloned);
            } else {
                const idx = try parseArrayIndex(rp.last_token);
                if (idx > arr.items.len) return error.IndexOutOfBounds;
                try arr.insert(arena, idx, cloned);
            }
        },
        else => return error.NotAnObject,
    }
}

fn removeAtPointer(arena: Allocator, root: *Value, ptr_str: []const u8) PatchError!Value {
    if (ptr_str.len == 0) return error.InvalidPointer;
    const rp = try resolveParent(arena, root, ptr_str);
    switch (rp.parent.*) {
        .object => |*obj| {
            const removed = obj.fetchOrderedRemove(rp.last_token) orelse return error.KeyNotFound;
            return removed.value;
        },
        .array => |*arr| {
            const idx = try parseArrayIndex(rp.last_token);
            if (idx >= arr.items.len) return error.IndexOutOfBounds;
            return arr.orderedRemove(idx);
        },
        else => return error.NotAnObject,
    }
}

fn replaceAtPointer(arena: Allocator, root: *Value, ptr_str: []const u8, val: Value) PatchError!void {
    if (ptr_str.len == 0) {
        root.* = try val.clone(arena);
        return;
    }
    const rp = try resolveParent(arena, root, ptr_str);
    const cloned = try val.clone(arena);
    switch (rp.parent.*) {
        .object => |*obj| {
            const existing = obj.getPtr(rp.last_token) orelse return error.KeyNotFound;
            existing.* = cloned;
        },
        .array => |*arr| {
            const idx = try parseArrayIndex(rp.last_token);
            if (idx >= arr.items.len) return error.IndexOutOfBounds;
            arr.items[idx] = cloned;
        },
        else => return error.NotAnObject,
    }
}

/// Применяет массив операций RFC 6902 JSON Patch к значению `base` и возвращает новый `Document`.
///
/// Исходный `base` не изменяется. При любой ошибке вся внутренняя арена очищается.
pub fn applyPatch(allocator: Allocator, base: Value, patch_val: Value) PatchError!Document {
    return applyPatchWith(allocator, base, patch_val, null);
}

/// Применяет RFC 6902 JSON Patch с необязательной диагностикой `PatchDiagnostics`.
pub fn applyPatchWith(
    allocator: Allocator,
    base: Value,
    patch_val: Value,
    diag: ?*PatchDiagnostics,
) PatchError!Document {
    if (diag) |d| d.reset();
    if (patch_val != .array) {
        if (diag) |d| d.set(0, "", "", "Patch document must be a JSON array.", .{});
        return error.InvalidPatch;
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();
    var root = try base.clone(aa);

    for (patch_val.array.items, 0..) |op_val, op_idx| {
        if (op_val != .object) {
            if (diag) |d| d.set(op_idx, "", "", "Patch operation must be an object.", .{});
            return error.InvalidPatch;
        }
        const obj = op_val.object;
        const op_field = obj.get("op") orelse {
            if (diag) |d| d.set(op_idx, "", "", "Missing required 'op' field.", .{});
            return error.MissingField;
        };
        if (op_field != .string) {
            if (diag) |d| d.set(op_idx, "", "", "'op' field must be a string.", .{});
            return error.TypeMismatch;
        }
        const op_name = op_field.string;

        const path_field = obj.get("path") orelse {
            if (diag) |d| d.set(op_idx, op_name, "", "Missing required 'path' field.", .{});
            return error.MissingField;
        };
        if (path_field != .string) {
            if (diag) |d| d.set(op_idx, op_name, "", "'path' field must be a string.", .{});
            return error.TypeMismatch;
        }
        const target_path = path_field.string;

        if (std.mem.eql(u8, op_name, "add")) {
            const v = obj.get("value") orelse {
                if (diag) |d| d.set(op_idx, op_name, target_path, "Missing required 'value' field.", .{});
                return error.MissingField;
            };
            addAtPointer(aa, &root, target_path, v) catch |err| {
                if (diag) |d| d.set(op_idx, op_name, target_path, "add failed: {s}", .{@errorName(err)});
                return err;
            };
        } else if (std.mem.eql(u8, op_name, "remove")) {
            _ = removeAtPointer(aa, &root, target_path) catch |err| {
                if (diag) |d| d.set(op_idx, op_name, target_path, "remove failed: {s}", .{@errorName(err)});
                return err;
            };
        } else if (std.mem.eql(u8, op_name, "replace")) {
            const v = obj.get("value") orelse {
                if (diag) |d| d.set(op_idx, op_name, target_path, "Missing required 'value' field.", .{});
                return error.MissingField;
            };
            replaceAtPointer(aa, &root, target_path, v) catch |err| {
                if (diag) |d| d.set(op_idx, op_name, target_path, "replace failed: {s}", .{@errorName(err)});
                return err;
            };
        } else if (std.mem.eql(u8, op_name, "move")) {
            const from_field = obj.get("from") orelse {
                if (diag) |d| d.set(op_idx, op_name, target_path, "Missing required 'from' field.", .{});
                return error.MissingField;
            };
            if (from_field != .string) {
                if (diag) |d| d.set(op_idx, op_name, target_path, "'from' field must be a string.", .{});
                return error.TypeMismatch;
            }
            const from_path = from_field.string;
            if (isDescendantPointer(from_path, target_path)) {
                if (diag) |d| d.set(op_idx, op_name, target_path, "Cannot move '{s}' into its own descendant.", .{from_path});
                return error.MoveIntoDescendant;
            }
            if (!std.mem.eql(u8, from_path, target_path)) {
                const moved = removeAtPointer(aa, &root, from_path) catch |err| {
                    if (diag) |d| d.set(op_idx, op_name, from_path, "move source failed: {s}", .{@errorName(err)});
                    return err;
                };
                addAtPointer(aa, &root, target_path, moved) catch |err| {
                    if (diag) |d| d.set(op_idx, op_name, target_path, "move destination failed: {s}", .{@errorName(err)});
                    return err;
                };
            } else {
                // Валидируем существование пути даже при перемещении в себя.
                _ = getPointerConst(&root, from_path) catch |err| {
                    if (diag) |d| d.set(op_idx, op_name, from_path, "move source failed: {s}", .{@errorName(err)});
                    return err;
                };
            }
        } else if (std.mem.eql(u8, op_name, "copy")) {
            const from_field = obj.get("from") orelse {
                if (diag) |d| d.set(op_idx, op_name, target_path, "Missing required 'from' field.", .{});
                return error.MissingField;
            };
            if (from_field != .string) {
                if (diag) |d| d.set(op_idx, op_name, target_path, "'from' field must be a string.", .{});
                return error.TypeMismatch;
            }
            const from_path = from_field.string;
            const src_ptr = getPointerConst(&root, from_path) catch |err| {
                if (diag) |d| d.set(op_idx, op_name, from_path, "copy source failed: {s}", .{@errorName(err)});
                return err;
            };
            const copied = try src_ptr.clone(aa);
            addAtPointer(aa, &root, target_path, copied) catch |err| {
                if (diag) |d| d.set(op_idx, op_name, target_path, "copy destination failed: {s}", .{@errorName(err)});
                return err;
            };
        } else if (std.mem.eql(u8, op_name, "test")) {
            const expected = obj.get("value") orelse {
                if (diag) |d| d.set(op_idx, op_name, target_path, "Missing required 'value' field.", .{});
                return error.MissingField;
            };
            const actual_ptr = getPointerConst(&root, target_path) catch |err| {
                if (diag) |d| d.set(op_idx, op_name, target_path, "test target failed: {s}", .{@errorName(err)});
                return err;
            };
            if (!actual_ptr.eql(expected)) {
                if (diag) |d| d.set(op_idx, op_name, target_path, "Test value mismatch.", .{});
                return error.TestFailed;
            }
        } else {
            if (diag) |d| d.set(op_idx, op_name, target_path, "Unknown patch operation '{s}'.", .{op_name});
            return error.InvalidOperation;
        }
    }

    return .{
        .arena = arena,
        .root = root,
    };
}

/// Вычисляет RFC 6902 JSON Patch, преобразующий `old_val` в `new_val`.
///
/// Гарантирует корректность свойства `applyPatch(old_val, diff(old_val, new_val)) == new_val`.
/// Не обещает математически минимального числа операций (для массивов сравнивает общий префикс
/// и хвост через `replace`/`add`/`remove`).
pub fn diff(allocator: Allocator, old_val: Value, new_val: Value) Allocator.Error!Document {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const aa = arena.allocator();

    var ops: Array = .empty;
    var path_buf: std.ArrayList(u8) = .empty;
    defer path_buf.deinit(aa);

    try diffValues(aa, &ops, &path_buf, old_val, new_val);
    return .{
        .arena = arena,
        .root = .{ .array = ops },
    };
}

fn pushOp(
    arena: Allocator,
    ops: *Array,
    op_name: []const u8,
    path_str: []const u8,
    maybe_val: ?Value,
) Allocator.Error!void {
    var obj: Object = .empty;
    try obj.put(arena, "op", .{ .string = try arena.dupe(u8, op_name) });
    try obj.put(arena, "path", .{ .string = try arena.dupe(u8, path_str) });
    if (maybe_val) |v| {
        try obj.put(arena, "value", try v.clone(arena));
    }
    try ops.append(arena, .{ .object = obj });
}

fn diffValues(
    arena: Allocator,
    ops: *Array,
    path_buf: *std.ArrayList(u8),
    old_val: Value,
    new_val: Value,
) Allocator.Error!void {
    if (old_val.eql(new_val)) return;

    if (old_val == .object and new_val == .object) {
        // Удаляем отсутствующие в new_val ключи.
        var oit = old_val.object.iterator();
        while (oit.next()) |entry| {
            const k = entry.key_ptr.*;
            if (!new_val.object.contains(k)) {
                const saved_len = path_buf.items.len;
                try appendPointerSegment(arena, path_buf, k);
                try pushOp(arena, ops, "remove", path_buf.items, null);
                path_buf.shrinkRetainingCapacity(saved_len);
            }
        }
        // Добавляем новые и рекурсивно сравниваем общие ключи.
        var nit = new_val.object.iterator();
        while (nit.next()) |entry| {
            const k = entry.key_ptr.*;
            const nv = entry.value_ptr.*;
            const saved_len = path_buf.items.len;
            try appendPointerSegment(arena, path_buf, k);
            if (old_val.object.get(k)) |ov| {
                try diffValues(arena, ops, path_buf, ov, nv);
            } else {
                try pushOp(arena, ops, "add", path_buf.items, nv);
            }
            path_buf.shrinkRetainingCapacity(saved_len);
        }
        return;
    }

    if (old_val == .array and new_val == .array) {
        const old_len = old_val.array.items.len;
        const new_len = new_val.array.items.len;
        const common = @min(old_len, new_len);
        for (0..common) |i| {
            const saved_len = path_buf.items.len;
            try appendPointerIndex(arena, path_buf, i);
            try diffValues(arena, ops, path_buf, old_val.array.items[i], new_val.array.items[i]);
            path_buf.shrinkRetainingCapacity(saved_len);
        }
        if (new_len > old_len) {
            for (old_len..new_len) |i| {
                const saved_len = path_buf.items.len;
                try appendPointerIndex(arena, path_buf, i);
                try pushOp(arena, ops, "add", path_buf.items, new_val.array.items[i]);
                path_buf.shrinkRetainingCapacity(saved_len);
            }
        } else if (old_len > new_len) {
            // Удаляем с конца, чтобы индексы более ранних элементов не смещались.
            var i = old_len;
            while (i > new_len) {
                i -= 1;
                const saved_len = path_buf.items.len;
                try appendPointerIndex(arena, path_buf, i);
                try pushOp(arena, ops, "remove", path_buf.items, null);
                path_buf.shrinkRetainingCapacity(saved_len);
            }
        }
        return;
    }

    try pushOp(arena, ops, "replace", path_buf.items, new_val);
}

fn appendPointerSegment(arena: Allocator, path_buf: *std.ArrayList(u8), key: []const u8) Allocator.Error!void {
    try path_buf.append(arena, '/');
    for (key) |c| {
        switch (c) {
            '~' => try path_buf.appendSlice(arena, "~0"),
            '/' => try path_buf.appendSlice(arena, "~1"),
            else => try path_buf.append(arena, c),
        }
    }
}

fn appendPointerIndex(arena: Allocator, path_buf: *std.ArrayList(u8), idx: usize) Allocator.Error!void {
    try path_buf.append(arena, '/');
    var num_buf: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&num_buf, "{d}", .{idx}) catch unreachable;
    try path_buf.appendSlice(arena, s);
}

/// Применяет стандартный RFC 7396 JSON Merge Patch и возвращает новый `Document`.
///
/// Семантика RFC 7396:
/// - если `patch` не объект, он целиком заменяет `target`;
/// - если `patch` объект, значение `null` удаляет соответствующий ключ из результата;
/// - массивы заменяются целиком;
/// - исходные `target` и `patch` не изменяются.
pub fn mergePatch(allocator: Allocator, target: Value, patch_val: Value) Allocator.Error!Document {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const root = try mergePatchRecursive(arena.allocator(), target, patch_val);
    return .{
        .arena = arena,
        .root = root,
    };
}

fn mergePatchRecursive(arena: Allocator, target: Value, patch_val: Value) Allocator.Error!Value {
    if (patch_val != .object) {
        return patch_val.clone(arena);
    }
    var result: Object = if (target == .object) blk: {
        const cloned = try target.clone(arena);
        break :blk cloned.object;
    } else .empty;

    var it = patch_val.object.iterator();
    while (it.next()) |entry| {
        const k = entry.key_ptr.*;
        const pv = entry.value_ptr.*;
        if (pv == .null) {
            _ = result.orderedRemove(k);
        } else {
            const existing = result.get(k) orelse .null;
            const merged = try mergePatchRecursive(arena, existing, pv);
            if (result.getPtr(k)) |ptr| {
                ptr.* = merged;
            } else {
                const kcopy = try arena.dupe(u8, k);
                try result.put(arena, kcopy, merged);
            }
        }
    }
    return .{ .object = result };
}
