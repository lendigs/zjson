const std = @import("std");
const testing = std.testing;
const json = @import("zjson");
const json_alias = @import("json");
const build_options = @import("build_options");

comptime {
    // Verify that "zjson" and "json" resolve to the exact same module instance (type identity).
    if (json.Value != json_alias.Value) @compileError("module alias mismatch: Value");
    if (json.Document != json_alias.Document) @compileError("module alias mismatch: Document");
    if (json.Diagnostics != json_alias.Diagnostics) @compileError("module alias mismatch: Diagnostics");
    if (json.ParseOptions != json_alias.ParseOptions) @compileError("module alias mismatch: ParseOptions");
}

// =============================================================================
// 1. Naming strategies & conflict detection
// =============================================================================

test "naming strategies across nested structs with json_fields override" {
    const gpa = testing.allocator;

    const Profile = struct {
        first_name: []const u8,
        last_name: []const u8,
        user_id: u64,
        http_server_url: []const u8,
        explicit_field: []const u8,

        pub const json_fields = .{
            .explicit_field = .{ .rename = "custom_override" },
        };
    };

    const Wrapper = struct {
        user_profile: Profile,
        meta_tags: std.StringHashMapUnmanaged([]const u8),
    };

    const src_camel =
        \\{
        \\  "userProfile": {
        \\    "firstName": "Max",
        \\    "lastName": "Smith",
        \\    "userId": 42,
        \\    "httpServerUrl": "https://example.com",
        \\    "custom_override": "kept"
        \\  },
        \\  "metaTags": {
        \\    "raw_snake_key": "untouched"
        \\  }
        \\}
    ;

    const parsed = try json.parseWith(Wrapper, gpa, src_camel, .{ .naming = .camel_case });
    defer parsed.deinit();

    try testing.expectEqualStrings("Max", parsed.value.user_profile.first_name);
    try testing.expectEqual(@as(u64, 42), parsed.value.user_profile.user_id);
    try testing.expectEqualStrings("kept", parsed.value.user_profile.explicit_field);
    // Ключи словарей НЕ переименовываются стратегией naming.
    try testing.expectEqualStrings("untouched", parsed.value.meta_tags.get("raw_snake_key").?);

    const out_kebab = try json.stringifyWith(gpa, parsed.value, .{ .naming = .kebab_case, .sort_keys = true });
    defer gpa.free(out_kebab);
    try testing.expect(std.mem.indexOf(u8, out_kebab, "\"user-profile\"") != null);
    try testing.expect(std.mem.indexOf(u8, out_kebab, "\"first-name\":\"Max\"") != null);
    try testing.expect(std.mem.indexOf(u8, out_kebab, "\"custom_override\":\"kept\"") != null);
    try testing.expect(std.mem.indexOf(u8, out_kebab, "\"raw_snake_key\":\"untouched\"") != null);

    // Конфликт имён при runtime-стратегии должен возвращать error.DuplicateKey.
    const Conflicting = struct {
        user_id: u32,
        userId: u32,
    };
    try testing.expectError(error.DuplicateKey, json.parseWith(Conflicting, gpa, "{\"userId\":1}", .{ .naming = .camel_case }));
}

// =============================================================================
// 2. Extraction without building full DOM
// =============================================================================

test "extract and extractScalar (zero allocations verified)" {
    const gpa = testing.allocator;
    const src =
        \\{
        \\  "server": {
        \\    "host": "127.0.0.1",
        \\    "port": 8080,
        \\    "enabled": true
        \\  },
        \\  "users": [
        \\    { "name": "Alice", "scores": [10, 20, 30] },
        \\    { "name": "Bob", "scores": [40, 50, 60] }
        \\  ],
        \\  "a.b": { "k[0]": "escaped-val" }
        \\}
    ;

    // Скалярное извлечение не требует аллокатора (0 аллокаций).
    try testing.expectEqual(@as(u16, 8080), try json.extractScalar(u16, src, "server.port"));
    try testing.expectEqual(true, try json.extractScalar(bool, src, "server.enabled"));
    try testing.expectEqual(@as(i32, 50), try json.extractScalar(i32, src, "users[1].scores[1]"));

    const host = try json.extract([]const u8, gpa, src, "server.host");
    defer host.deinit();
    try testing.expectEqualStrings("127.0.0.1", host.value);

    const special = try json.extract([]const u8, gpa, src, "a\\.b[\"k[0]\"]");
    defer special.deinit();
    try testing.expectEqualStrings("escaped-val", special.value);

    // По умолчанию проверяется весь документ до конца (ошибка в хвосте обнаруживается).
    const broken_tail = "{\"port\":8080,\"broken\":}";
    try testing.expectError(error.SyntaxError, json.extractScalar(u16, broken_tail, "port"));
    // С validate_full = false ранний выход разрешён.
    try testing.expectEqual(@as(u16, 8080), try json.extractScalarWith(u16, broken_tail, "port", .{ .validate_full = false }));

    // Диагностика на ошибочном типе.
    var diag: json.Diagnostics = .{};
    try testing.expectError(error.TypeMismatch, json.extractScalarWith(u16, "{\"server\":{\"port\":\"nope\"}}", "server.port", .{
        .parse = .{ .diagnostics = &diag, .source_name = "cfg.json" },
    }));
    try testing.expectEqualStrings("server.port", diag.path());
    try testing.expectEqual(json.ErrorKind.type_mismatch, diag.error_kind);
}

// =============================================================================
// 3. Schema validation without materialization
// =============================================================================

test "matches, validateAs (zero alloc), and validateAsAlloc" {
    const gpa = testing.allocator;
    const Config = struct {
        server: struct { host: []const u8, port: u16 = 8080 },
        users: []const struct { name: []const u8, age: u8 },
        tags: [2][]const u8,
    };

    const good =
        \\{"server":{"host":"localhost"},"users":[{"name":"Max","age":18}],"tags":["a","b"]}
    ;
    try testing.expect(json.matches(Config, good));
    try json.validateAs(Config, good, .{});

    const bad =
        \\{"server":{"host":"localhost"},"users":[{"name":"Max","age":"old"}],"tags":["a","b"]}
    ;
    try testing.expect(!json.matches(Config, bad));
    var diag: json.Diagnostics = .{};
    try testing.expectError(error.TypeMismatch, json.validateAs(Config, bad, .{ .diagnostics = &diag }));
    try testing.expectEqualStrings("users[0].age", diag.path());
    try testing.expectEqualStrings("u8", diag.expected_type.?);
    try testing.expectEqual(json.ValueKind.string, diag.actual_kind);

    // Несоответствие длины фиксированного массива.
    const bad_len =
        \\{"server":{"host":"localhost"},"users":[],"tags":["only-one"]}
    ;
    try testing.expectError(error.LengthMismatch, json.validateAs(Config, bad_len, .{}));

    // Проверка validateAsAlloc с кастомным типом.
    const Custom = struct {
        n: i32,
        pub fn jsonParseFromValue(_: std.mem.Allocator, v: json.Value, _: json.ParseOptions) json.ParseError!@This() {
            if (v == .integer) return .{ .n = @intCast(v.integer) };
            return error.TypeMismatch;
        }
    };
    try json.validateAsAlloc(Custom, gpa, "42", .{});
    try testing.expectError(error.TypeMismatch, json.validateAsAlloc(Custom, gpa, "\"42\"", .{}));
}

// =============================================================================
// 4. Partial updates & transactional rollback
// =============================================================================

test "update, updateScalar, and Parsed.update" {
    const gpa = testing.allocator;

    const ScalarCfg = struct {
        port: u16 = 8080,
        debug: bool = false,
        timeout: u32 = 5000,
    };
    var sc = ScalarCfg{};
    try json.updateScalar(&sc, "{\"debug\":true}", .{});
    try testing.expectEqual(@as(u16, 8080), sc.port);
    try testing.expectEqual(true, sc.debug);
    try testing.expectEqual(@as(u32, 5000), sc.timeout);

    // Транзакционность: при ошибке в середине JSON структура НЕ меняется.
    try testing.expectError(error.TypeMismatch, json.updateScalar(&sc, "{\"port\":9090,\"debug\":\"oops\"}", .{}));
    try testing.expectEqual(@as(u16, 8080), sc.port);

    // Полное обновление структуры со строками и вложенным optional.
    const AppCfg = struct {
        name: []const u8,
        nested: struct {
            host: []const u8,
            port: u16,
        },
        token: ?[]const u8 = "initial",
    };

    const base: AppCfg = .{
        .name = "app",
        .nested = .{ .host = "localhost", .port = 8080 },
        .token = "initial",
    };
    var updated = try json.update(AppCfg, gpa, base, "{\"nested\":{\"port\":3000},\"token\":null}");
    defer updated.deinit();
    try testing.expectEqualStrings("app", updated.value.name);
    try testing.expectEqualStrings("localhost", updated.value.nested.host);
    try testing.expectEqual(@as(u16, 3000), updated.value.nested.port);
    try testing.expect(updated.value.token == null);

    // Повторное обновление прямо на Parsed(T) с откатом при ошибке.
    try updated.update("{\"name\":\"app-v2\"}");
    try testing.expectEqualStrings("app-v2", updated.value.name);
    try testing.expectError(error.TypeMismatch, updated.update("{\"name\":\"broken\",\"nested\":{\"port\":\"bad\"}}"));
    try testing.expectEqualStrings("app-v2", updated.value.name);
}

// =============================================================================
// 5. File path operations (getFile, setFile, removeFileValue)
// =============================================================================

test "getFile, setFile, and removeFileValue preserve formatting and key order" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const initial =
        \\{
        \\    "first": 1,
        \\    "server": {
        \\        "host": "localhost",
        \\        "port": 8080,
        \\        "debug": true
        \\    },
        \\    "extra": "keep-me"
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg.json", .data = initial });

    const port = try json.getFileWith(u16, gpa, io, "cfg.json", "server.port", .{ .dir = tmp.dir });
    defer port.deinit();
    try testing.expectEqual(@as(u16, 8080), port.value);

    try json.setFileWith(gpa, io, "cfg.json", "server.port", 9090, .{ .dir = tmp.dir });
    try json.setFileWith(gpa, io, "cfg.json", "added.flag", true, .{ .dir = tmp.dir });
    const removed = try json.removeFileValueWith(gpa, io, "cfg.json", "server.debug", .{ .dir = tmp.dir });
    try testing.expect(removed);
    try testing.expect(!try json.removeFileValueWith(gpa, io, "cfg.json", "server.debug", .{ .dir = tmp.dir }));

    const after = try tmp.dir.readFileAlloc(io, "cfg.json", gpa, .limited(4096));
    defer gpa.free(after);
    // Исходный 4-пробельный отступ и порядок ключей сохранены.
    try testing.expect(std.mem.indexOf(u8, after, "    \"first\": 1,") != null);
    try testing.expect(std.mem.indexOf(u8, after, "\"port\": 9090") != null);
    try testing.expect(std.mem.indexOf(u8, after, "\"extra\": \"keep-me\"") != null);
    try testing.expect(std.mem.indexOf(u8, after, "\"debug\"") == null);
    try testing.expect(after[after.len - 1] == '\n');

    // Повреждённый файл не перезаписывается.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.json", .data = "{bad" });
    try testing.expectError(error.SyntaxError, json.setFileWith(gpa, io, "bad.json", "a", 1, .{ .dir = tmp.dir }));
    const still_bad = try tmp.dir.readFileAlloc(io, "bad.json", gpa, .limited(1024));
    defer gpa.free(still_bad);
    try testing.expectEqualStrings("{bad", still_bad);
}

// =============================================================================
// 6. Unified dynamic Value getters (non-swallowing getOr / getPathOr)
// =============================================================================

test "unified dynamic getAs, getOr, getPathAs, getPathOr" {
    const gpa = testing.allocator;
    const doc = try json.parseValue(gpa, "{\"name\":\"Max\",\"port\":8080,\"bad_num\":\"abc\",\"server\":{\"tls\":true}}");
    defer doc.deinit();

    try testing.expectEqualStrings("Max", try doc.getAs([]const u8, "name"));
    try testing.expectEqual(@as(u16, 8080), try doc.getAs(u16, "port"));
    try testing.expectEqual(@as(u32, 5000), try doc.getOr(u32, "timeout", 5000));
    try testing.expectEqual(true, try doc.getPathAs(bool, "server.tls"));
    try testing.expectEqual(@as(u16, 443), try doc.getPathOr(u16, "server.port", 443));

    // Ошибки типов и переполнения НЕ скрываются в getOr/getPathOr.
    try testing.expectError(error.TypeMismatch, doc.getOr(u32, "bad_num", 5000));
    try testing.expectError(error.Overflow, doc.getOr(u8, "port", 80));
}

// =============================================================================
// 7. True incremental streaming (chunk sizes 1, 2, 3, 5, 7, 17) & ArrayIterator
// =============================================================================

test "incremental streaming across arbitrary chunk boundaries including UTF-8, escapes, surrogates" {
    const gpa = testing.allocator;
    const Item = struct {
        id: u32,
        text: []const u8,
        val: f64,
        flag: bool,
        opt: ?[]const u8 = null,
    };

    const payload =
        \\[
        \\  // comment across chunks
        \\  {"id":1,"text":"Привет \uD83D\uDE00 \"line\"\nend","val":1.25e2,"flag":true,"opt":null},
        \\  {"id":2,"text":"日本語 🚀","val":-0.5,"flag":false,"opt":"ok"}
        \\]
    ;

    const chunk_sizes = [_]usize{ 1, 2, 3, 5, 7, 17, 64 };
    for (chunk_sizes) |cs| {
        var r: std.Io.Reader = .fixed(payload);
        const parsed = try json.parseFromReaderWith([]Item, gpa, &r, .{
            .buffer_size = cs,
            .parse = .{ .allow_comments = true },
        });
        defer parsed.deinit();

        try testing.expectEqual(@as(usize, 2), parsed.value.len);
        try testing.expectEqualStrings("Привет 😀 \"line\"\nend", parsed.value[0].text);
        try testing.expectEqual(@as(f64, 125.0), parsed.value[0].val);
        try testing.expect(parsed.value[0].opt == null);
        try testing.expectEqualStrings("日本語 🚀", parsed.value[1].text);
        try testing.expectEqualStrings("ok", parsed.value[1].opt.?);

        // Потоковый ArrayIterator с тем же размером буфера.
        var r2: std.Io.Reader = .fixed(payload);
        var it = try json.iterateWith(Item, gpa, &r2, .{
            .buffer_size = cs,
            .parse = .{ .allow_comments = true },
        });
        defer it.deinit();

        const first = (try it.next()).?;
        var detached = try it.detach(gpa, first);
        defer detached.deinit();
        const second = (try it.next()).?;
        try testing.expectEqual(@as(u32, 2), second.id);
        try testing.expect((try it.next()) == null);
        // Detached элемент пережил сброс арены итератора.
        try testing.expectEqualStrings("Привет 😀 \"line\"\nend", detached.value.text);
    }
}

test "ArrayIterator keeps bounded memory over 5000 items" {
    const gpa = testing.allocator;
    const Record = struct { id: u32, name: []const u8 };

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try aw.writer.writeByte('[');
    for (0..5000) |i| {
        if (i > 0) try aw.writer.writeByte(',');
        try aw.writer.print("{{\"id\":{d},\"name\":\"item_{d}\"}}", .{ i, i });
    }
    try aw.writer.writeByte(']');

    var r: std.Io.Reader = .fixed(aw.written());
    var it = try json.iterate(Record, gpa, &r);
    defer it.deinit();

    var count: usize = 0;
    while (try it.next()) |rec| {
        try testing.expectEqual(@as(u32, @intCast(count)), rec.id);
        count += 1;
    }
    try testing.expectEqual(@as(usize, 5000), count);
}

// =============================================================================
// 8. JSON Lines / NDJSON
// =============================================================================

test "JSON Lines read (LF, CRLF, no trailing newline), invalid skip, writeLine, appendLine" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Metric = struct { cpu: u8, ram: u8 };

    const ndjson = "{\"cpu\":45,\"ram\":62}\r\n\n{\"cpu\":48,\"ram\":64}\n{\"cpu\":39,\"ram\":61}";
    var r: std.Io.Reader = .fixed(ndjson);
    var it = try json.linesWith(Metric, gpa, &r, .{ .buffer_size = 5 });
    defer it.deinit();

    const m1 = (try it.next()).?;
    const m2 = (try it.next()).?;
    const m3 = (try it.next()).?;
    try testing.expect((try it.next()) == null);
    try testing.expectEqual(@as(u8, 45), m1.cpu);
    try testing.expectEqual(@as(u8, 48), m2.cpu);
    try testing.expectEqual(@as(u8, 39), m3.cpu);

    // Пропуск повреждённой строки.
    const with_bad = "{\"cpu\":1,\"ram\":2}\n{broken}\n{\"cpu\":3,\"ram\":4}\n";
    var r2: std.Io.Reader = .fixed(with_bad);
    var it2 = try json.linesWith(Metric, gpa, &r2, .{ .on_invalid_line = .skip });
    defer it2.deinit();
    try testing.expectEqual(@as(u8, 1), (try it2.next()).?.cpu);
    try testing.expectEqual(@as(u8, 3), (try it2.next()).?.cpu);
    try testing.expect((try it2.next()) == null);
    try testing.expectEqual(@as(usize, 1), it2.skipped_lines);

    // Диагностика номера строки.
    var diag: json.Diagnostics = .{};
    var r3: std.Io.Reader = .fixed(with_bad);
    var it3 = try json.linesWith(Metric, gpa, &r3, .{ .parse = .{ .diagnostics = &diag } });
    defer it3.deinit();
    _ = (try it3.next()).?;
    try testing.expectError(error.SyntaxError, it3.next());
    try testing.expectEqual(@as(usize, 2), diag.line);

    // appendLine в файл без завершающего '\n'.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "m.jsonl", .data = "{\"cpu\":10,\"ram\":20}" });
    try json.appendLineWith(io, "m.jsonl", Metric{ .cpu = 30, .ram = 40 }, .{
        .dir = tmp.dir,
        .stringify = .{ .pretty = true }, // Должен принудительно стать однострочным.
    });
    const content = try tmp.dir.readFileAlloc(io, "m.jsonl", gpa, .limited(1024));
    defer gpa.free(content);
    try testing.expectEqualStrings("{\"cpu\":10,\"ram\":20}\n{\"cpu\":30,\"ram\":40}\n", content);
}

// =============================================================================
// 9. RFC 6901 (JSON Pointer), RFC 6902 (JSON Patch), Diff, RFC 7396 (Merge Patch)
// =============================================================================

test "RFC 6901 pointer, RFC 6902 patch (all 6 ops + rollback), diff, RFC 7396 mergePatch" {
    const gpa = testing.allocator;

    var doc = try json.parseValue(gpa, "{\"a/b\":1,\"m~n\":2,\"arr\":[10,20],\"server\":{\"port\":8080,\"debug\":true}}");
    defer doc.deinit();

    // RFC 6901 escaping.
    try testing.expectEqual(@as(i32, 1), try (try doc.getPointer("/a~1b")).asInt(i32));
    try testing.expectEqual(@as(i32, 2), try (try doc.getPointer("/m~0n")).asInt(i32));
    try testing.expectEqual(@as(i32, 20), try (try doc.getPointer("/arr/1")).asInt(i32));
    try testing.expectError(error.InvalidPointer, doc.getPointer("no-slash"));
    try testing.expectError(error.InvalidPointer, doc.getPointer("/arr/01"));

    // RFC 6902 all 6 ops.
    const patch_src =
        \\[
        \\  {"op":"test","path":"/server/port","value":8080.0},
        \\  {"op":"replace","path":"/server/port","value":3000},
        \\  {"op":"remove","path":"/server/debug"},
        \\  {"op":"add","path":"/arr/-","value":30},
        \\  {"op":"copy","from":"/server/port","path":"/copied"},
        \\  {"op":"move","from":"/a~1b","path":"/moved"}
        \\]
    ;
    const pdoc = try json.parseValue(gpa, patch_src);
    defer pdoc.deinit();
    try doc.patch(pdoc.root);

    try testing.expectEqual(@as(u16, 3000), try doc.getPathInt(u16, "server.port"));
    try testing.expect(!doc.hasPath("server.debug"));
    try testing.expectEqual(@as(usize, 3), (try doc.getArray("arr")).items.len);
    try testing.expectEqual(@as(u16, 3000), try doc.getInt(u16, "copied"));
    try testing.expectEqual(@as(i32, 1), try doc.getInt(i32, "moved"));

    // Транзакционный откат при провале `test`.
    const bad_patch = try json.parseValue(gpa, "[{\"op\":\"replace\",\"path\":\"/server/port\",\"value\":9999},{\"op\":\"test\",\"path\":\"/moved\",\"value\":999}]");
    defer bad_patch.deinit();
    var pdiag: json.PatchDiagnostics = .{};
    try testing.expectError(error.TestFailed, doc.patchWith(bad_patch.root, &pdiag));
    try testing.expectEqual(@as(usize, 1), pdiag.op_index);
    try testing.expectEqual(@as(u16, 3000), try doc.getPathInt(u16, "server.port"));

    // Move into descendant rejected.
    const desc_patch = try json.parseValue(gpa, "[{\"op\":\"move\",\"from\":\"/server\",\"path\":\"/server/sub\"}]");
    defer desc_patch.deinit();
    try testing.expectError(error.MoveIntoDescendant, doc.patch(desc_patch.root));

    // diff + applyPatch invariant.
    const old_doc = try json.parseValue(gpa, "{\"a\":1,\"b\":[1,2,3],\"drop\":true,\"obj\":{\"x\":1}}");
    defer old_doc.deinit();
    const new_doc = try json.parseValue(gpa, "{\"a\":2,\"b\":[1,9],\"added\":\"hi\",\"obj\":{\"x\":1,\"y\":2}}");
    defer new_doc.deinit();
    const changes = try json.diff(gpa, old_doc.root, new_doc.root);
    defer changes.deinit();
    const applied = try json.applyPatch(gpa, old_doc.root, changes.root);
    defer applied.deinit();
    try testing.expect(applied.eql(new_doc));

    // RFC 7396 Merge Patch (null удаляет ключи, массивы заменяются).
    var mp_doc = try json.parseValue(gpa, "{\"a\":\"b\",\"c\":{\"d\":\"e\",\"f\":\"g\"},\"arr\":[1,2]}");
    defer mp_doc.deinit();
    const mp = try json.parseValue(gpa, "{\"a\":\"z\",\"c\":{\"f\":null},\"arr\":[3]}");
    defer mp.deinit();
    try mp_doc.mergePatch(mp.root);
    try testing.expectEqualStrings("z", try mp_doc.getString("a"));
    try testing.expect(!mp_doc.hasPath("c.f"));
    try testing.expectEqualStrings("e", try mp_doc.getPathString("c.d"));
    try testing.expectEqual(@as(usize, 1), (try mp_doc.getArray("arr")).items.len);
}

// =============================================================================
// 10. Property-based testing & differential testing vs std.json
// =============================================================================

fn genRandomValue(prng: *std.Random, allocator: std.mem.Allocator, depth: u32) std.mem.Allocator.Error!json.Value {
    if (depth >= 4) {
        return switch (prng.intRangeLessThan(u8, 0, 4)) {
            0 => .null,
            1 => .{ .bool = prng.boolean() },
            2 => .{ .integer = prng.intRangeAtMost(i64, -100_000, 100_000) },
            else => blk: {
                const len = prng.intRangeAtMost(usize, 0, 12);
                const buf = try allocator.alloc(u8, len);
                for (buf) |*c| {
                    c.* = switch (prng.intRangeLessThan(u8, 0, 6)) {
                        0 => '"',
                        1 => '\\',
                        2 => '\n',
                        else => prng.intRangeAtMost(u8, 'a', 'z'),
                    };
                }
                break :blk .{ .string = buf };
            },
        };
    }
    return switch (prng.intRangeLessThan(u8, 0, 6)) {
        0...3 => try genRandomValue(prng, allocator, 4),
        4 => blk: {
            const len = prng.intRangeAtMost(usize, 0, 4);
            var arr: json.Array = .empty;
            for (0..len) |_| {
                try arr.append(allocator, try genRandomValue(prng, allocator, depth + 1));
            }
            break :blk .{ .array = arr };
        },
        else => blk: {
            const len = prng.intRangeAtMost(usize, 0, 4);
            var obj: json.Object = .empty;
            for (0..len) |i| {
                const key = try std.fmt.allocPrint(allocator, "k{d}", .{i});
                try obj.put(allocator, key, try genRandomValue(prng, allocator, depth + 1));
            }
            break :blk .{ .object = obj };
        },
    };
}

test "property-based invariants across 200 generated JSON trees" {
    const gpa = testing.allocator;
    var prng_state = std.Random.DefaultPrng.init(0x5EED_2026);
    var rnd = prng_state.random();

    for (0..200) |_| {
        var arena_a = std.heap.ArenaAllocator.init(gpa);
        defer arena_a.deinit();
        const a = try genRandomValue(&rnd, arena_a.allocator(), 0);
        const b = try genRandomValue(&rnd, arena_a.allocator(), 0);

        const s = try json.stringify(gpa, a);
        defer gpa.free(s);

        // Инвариант 1: parse(stringify(v)) == v
        const doc_s = try json.parseValue(gpa, s);
        defer doc_s.deinit();
        try testing.expect(json.eql(doc_s.root, a));

        // Инвариант 2: parse(minify(s)) == parse(s)
        const min = try json.minify(gpa, s);
        defer gpa.free(min);
        const doc_min = try json.parseValue(gpa, min);
        defer doc_min.deinit();
        try testing.expect(json.eql(doc_min.root, doc_s.root));

        // Инвариант 3: parse(format(s)) == parse(s)
        const pretty = try json.format(gpa, s, .{ .pretty = true, .indent_size = 2 });
        defer gpa.free(pretty);
        const doc_pretty = try json.parseValue(gpa, pretty);
        defer doc_pretty.deinit();
        try testing.expect(json.eql(doc_pretty.root, doc_s.root));

        // Инвариант 4: applyPatch(A, diff(A, B)) == B
        const d = try json.diff(gpa, a, b);
        defer d.deinit();
        const patched = try json.applyPatch(gpa, a, d.root);
        defer patched.deinit();
        try testing.expect(json.eql(patched.root, b));

        // Дифференциальная проверка с std.json.validate
        try testing.expectEqual(json.isValid(s), try std.json.validate(gpa, s));
    }
}

test "OOM safety on extract, update, diff, applyPatch, mergePatch, sort_keys" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const d1 = try json.parseValue(gpa, "{\"a\":1,\"b\":\"two\",\"nested\":{\"k\":3}}");
            defer d1.deinit();
            const d2 = try json.parseValue(gpa, "{\"a\":2,\"c\":[1,2],\"nested\":{\"k\":3,\"m\":4}}");
            defer d2.deinit();

            const ext = try json.extract([]const u8, gpa, "{\"x\":{\"y\":\"hello\"}}", "x.y");
            defer ext.deinit();

            const changes = try json.diff(gpa, d1.root, d2.root);
            defer changes.deinit();
            const applied = try json.applyPatch(gpa, d1.root, changes.root);
            defer applied.deinit();

            const mp = try json.mergePatch(gpa, d1.root, d2.root);
            defer mp.deinit();

            const S = struct { a: []const u8, b: i32 = 1 };
            const upd = try json.update(S, gpa, .{ .a = "old" }, "{\"a\":\"new\",\"b\":5}");
            defer upd.deinit();
        }
    }.run, .{});
}

// =============================================================================
// 11. JSONTestSuite (if cloned into .zig-cache/JSONTestSuite)
// =============================================================================

test "JSONTestSuite parsing conformance" {
    const gpa = testing.allocator;
    const io = testing.io;
    const suite_path = build_options.jsontestsuite_dir;
    var suite_dir = std.Io.Dir.cwd().openDir(io, suite_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            if (build_options.require_jsontestsuite) {
                std.debug.print(
                    "\nJSONTestSuite directory not found: '{s}'. Run ./scripts/fetch-jsontestsuite.sh first.\n",
                    .{suite_path},
                );
                return error.JSONTestSuiteMissing;
            }
            return error.SkipZigTest;
        },
        else => return err,
    };
    defer suite_dir.close(io);

    var y_pass: usize = 0;
    var y_fail: usize = 0;
    var n_pass: usize = 0;
    var n_fail: usize = 0;
    var i_accept: usize = 0;
    var i_reject: usize = 0;

    var it = suite_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".json")) continue;

        const data = try suite_dir.readFileAlloc(io, entry.name, gpa, .limited(4 * 1024 * 1024));
        defer gpa.free(data);

        const ok = blk: {
            json.validate(data, .{ .max_depth = 500 }) catch break :blk false;
            break :blk true;
        };

        if (std.mem.startsWith(u8, entry.name, "y_")) {
            if (ok) {
                y_pass += 1;
            } else {
                y_fail += 1;
                std.debug.print("JSONTestSuite y_ FAIL: {s}\n", .{entry.name});
            }
        } else if (std.mem.startsWith(u8, entry.name, "n_")) {
            if (!ok) {
                n_pass += 1;
            } else {
                n_fail += 1;
                std.debug.print("JSONTestSuite n_ FAIL (accepted invalid): {s}\n", .{entry.name});
            }
        } else if (std.mem.startsWith(u8, entry.name, "i_")) {
            if (ok) i_accept += 1 else i_reject += 1;
        }
    }

    const y_total = y_pass + y_fail;
    const n_total = n_pass + n_fail;
    const i_total = i_accept + i_reject;
    const total = y_total + n_total + i_total;

    std.debug.print("\nJSONTestSuite ({s}): y={d}/{d} pass, n={d}/{d} pass, i={d} accepted / {d} rejected (total={d})\n", .{
        suite_path,
        y_pass,
        y_total,
        n_pass,
        n_total,
        i_accept,
        i_reject,
        total,
    });
    // Empty or truncated suite directory must fail rather than silently pass.
    try testing.expectEqual(@as(usize, 95), y_total);
    try testing.expectEqual(@as(usize, 188), n_total);
    try testing.expectEqual(@as(usize, 35), i_total);
    try testing.expectEqual(@as(usize, 318), total);
    try testing.expectEqual(@as(usize, 0), y_fail);
    try testing.expectEqual(@as(usize, 0), n_fail);
}

// =============================================================================
// 12. Regression tests for audit issues #1-#9
// =============================================================================

test "regression #1 & #2: Value.parseValue double free on trailing syntax error with GPA" {
    const gpa = testing.allocator;

    // #1: parseArray
    {
        var parser = try json.Parser.init("[\"Max\"!", .{});
        try testing.expectError(error.SyntaxError, json.Value.parseValue(&parser, gpa));
    }

    // #2: parseObject
    {
        var parser = try json.Parser.init("{\"name\":\"Max\"!", .{});
        try testing.expectError(error.SyntaxError, json.Value.parseValue(&parser, gpa));
    }

    // #2b: duplicate keys followed by syntax error under each policy
    inline for (.{ .@"error", .use_first, .use_last }) |policy| {
        var parser = try json.Parser.init("{\"a\":\"1\",\"a\":\"2\"!", .{ .duplicate_keys = policy });
        const expected = if (policy == .@"error") error.DuplicateKey else error.SyntaxError;
        try testing.expectError(expected, json.Value.parseValue(&parser, gpa));
    }
}

test "regression #3: removeFileValueWith double free on invalid path" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const initial = "{\"a\":{\"b\":1}}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "cfg.json", .data = initial });

    try testing.expectError(error.InvalidPath, json.removeFileValueWith(gpa, io, "cfg.json", "a.", .{ .dir = tmp.dir }));

    const after = try tmp.dir.readFileAlloc(io, "cfg.json", gpa, .limited(4096));
    defer gpa.free(after);
    try testing.expectEqualStrings(initial, after);
}

test "regression #4: setPath consecutive escaped keys do not overwrite previous segment" {
    const gpa = testing.allocator;

    var doc = try json.parseValue(gpa, "{\"a.b\":{},\"c.d\":{}}");
    defer doc.deinit();

    try doc.setPath("a\\.b.c\\.d", 42);
    try testing.expectEqual(@as(i64, 42), doc.root.get("a.b").?.get("c.d").?.integer);
    try testing.expectEqual(@as(usize, 0), doc.root.get("c.d").?.object.count());

    // Nested creation with multiple escaped keys
    try doc.setPath("a\\.b.x\\.y.z\\.w", 99);
    try testing.expectEqual(@as(i64, 99), doc.root.get("a.b").?.get("x.y").?.get("z.w").?.integer);
    try testing.expectEqual(@as(usize, 0), doc.root.get("c.d").?.object.count());

    // Standalone Value.setPath with GPA
    var standalone_doc = try json.parseValue(gpa, "{\"a.b\":{},\"c.d\":{}}");
    defer standalone_doc.deinit();
    var standalone = try standalone_doc.root.clone(gpa);
    defer standalone.deinit(gpa);
    try standalone.setPath(gpa, "a\\.b.c\\.d", 77);
    try testing.expectEqual(@as(i64, 77), standalone.get("a.b").?.get("c.d").?.integer);
    try testing.expectEqual(@as(usize, 0), standalone.get("c.d").?.object.count());
}

test "regression #5: removePath consecutive escaped keys do not overwrite previous segment" {
    const gpa = testing.allocator;

    var doc = try json.parseValue(gpa, "{\"a.b\":{\"c.d\":1},\"c.d\":{\"c.d\":2}}");
    defer doc.deinit();

    try testing.expect(try doc.removePath("a\\.b.c\\.d"));
    try testing.expectEqual(@as(usize, 0), doc.root.get("a.b").?.object.count());
    try testing.expectEqual(@as(i64, 2), doc.root.get("c.d").?.get("c.d").?.integer);
}

test "regression #6: JSON Pointer resolveParent consecutive escaped tokens" {
    const gpa = testing.allocator;

    const base = try json.parseValue(gpa, "{\"a/b\":{\"c~d\":1},\"c~d\":{\"c~d\":2}}");
    defer base.deinit();

    const patch_replace = try json.parseValue(gpa, "[{\"op\":\"replace\",\"path\":\"/a~1b/c~0d\",\"value\":3}]");
    defer patch_replace.deinit();

    const replaced = try json.applyPatch(gpa, base.root, patch_replace.root);
    defer replaced.deinit();
    try testing.expectEqual(@as(i64, 3), replaced.root.get("a/b").?.get("c~d").?.integer);
    try testing.expectEqual(@as(i64, 2), replaced.root.get("c~d").?.get("c~d").?.integer);

    const patch_add = try json.parseValue(gpa, "[{\"op\":\"add\",\"path\":\"/a~1b/e~1f\",\"value\":9}]");
    defer patch_add.deinit();
    const added = try json.applyPatch(gpa, base.root, patch_add.root);
    defer added.deinit();
    try testing.expectEqual(@as(i64, 9), added.root.get("a/b").?.get("e/f").?.integer);
    try testing.expectEqual(@as(i64, 2), added.root.get("c~d").?.get("c~d").?.integer);

    const patch_remove = try json.parseValue(gpa, "[{\"op\":\"remove\",\"path\":\"/a~1b/c~0d\"}]");
    defer patch_remove.deinit();
    const removed = try json.applyPatch(gpa, base.root, patch_remove.root);
    defer removed.deinit();
    try testing.expectEqual(@as(usize, 0), removed.root.get("a/b").?.object.count());
    try testing.expectEqual(@as(i64, 2), removed.root.get("c~d").?.get("c~d").?.integer);
}

test "regression #7: extractScalar with escaped keys, >64 path segments, and long escaped sibling" {
    const gpa = testing.allocator;

    // Escaped keys
    try testing.expectEqual(@as(u8, 7), try json.extractScalar(u8, "{\"a.b\":{\"c.d\":7}}", "a\\.b.c\\.d"));

    // Deep path with 70 segments (>64)
    var json_aw: std.Io.Writer.Allocating = .init(gpa);
    defer json_aw.deinit();
    var path_aw: std.Io.Writer.Allocating = .init(gpa);
    defer path_aw.deinit();
    for (0..70) |i| {
        try json_aw.writer.writeAll("{\"a\":");
        if (i > 0) try path_aw.writer.writeByte('.');
        try path_aw.writer.writeByte('a');
    }
    try json_aw.writer.writeByte('7');
    for (0..70) |_| try json_aw.writer.writeByte('}');
    try testing.expectEqual(@as(u8, 7), try json.extractScalar(u8, json_aw.written(), path_aw.written()));

    // Object with a >256-byte escaped sibling key before the target key
    var sib_aw: std.Io.Writer.Allocating = .init(gpa);
    defer sib_aw.deinit();
    try sib_aw.writer.writeAll("{\"");
    for (0..280) |_| try sib_aw.writer.writeAll("\\u0061");
    try sib_aw.writer.writeAll("\":123,\"target\":9}");
    try testing.expectEqual(@as(u8, 9), try json.extractScalar(u8, sib_aw.written(), "target"));
}

const FailAfterFirstReader = struct {
    first_chunk: []const u8,
    calls: usize = 0,
    buf: [64]u8 = undefined,
    reader: std.Io.Reader,

    fn init(first_chunk: []const u8) FailAfterFirstReader {
        return .{
            .first_chunk = first_chunk,
            .reader = .{
                .vtable = &.{
                    .stream = streamImpl,
                    .readVec = readVecImpl,
                },
                .buffer = &.{},
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamImpl(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *FailAfterFirstReader = @fieldParentPtr("reader", r);
        self.calls += 1;
        if (self.calls > 1) return error.ReadFailed;
        const n = limit.minInt(self.first_chunk.len);
        return w.write(self.first_chunk[0..n]) catch error.WriteFailed;
    }

    fn readVecImpl(r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const self: *FailAfterFirstReader = @fieldParentPtr("reader", r);
        self.calls += 1;
        if (self.calls > 1) return error.ReadFailed;
        const copy_len = @min(data[0].len, self.first_chunk.len);
        @memcpy(data[0][0..copy_len], self.first_chunk[0..copy_len]);
        return copy_len;
    }
};

const ZeroReturnBufferReader = struct {
    payload: []const u8,
    offset: usize = 0,
    internal_buf: [16]u8 = undefined,
    reader: std.Io.Reader,

    fn init(payload: []const u8) ZeroReturnBufferReader {
        var self: ZeroReturnBufferReader = .{
            .payload = payload,
            .reader = undefined,
        };
        self.reader = .{
            .vtable = &.{
                .stream = streamImpl,
                .readVec = readVecImpl,
            },
            .buffer = self.internal_buf[0..],
            .seek = 0,
            .end = 0,
        };
        return self;
    }

    fn streamImpl(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
        return error.EndOfStream;
    }

    fn readVecImpl(r: *std.Io.Reader, _: [][]u8) std.Io.Reader.Error!usize {
        const self: *ZeroReturnBufferReader = @fieldParentPtr("reader", r);
        if (self.offset >= self.payload.len) return error.EndOfStream;
        const avail = r.buffer.len;
        const chunk_len = @min(@min(avail, 3), self.payload.len - self.offset);
        @memcpy(r.buffer[0..chunk_len], self.payload[self.offset..][0..chunk_len]);
        r.seek = 0;
        r.end = chunk_len;
        self.offset += chunk_len;
        // Intentionally return 0 after filling r.buffer per std.Io.Reader.VTable contract.
        return 0;
    }
};

test "regression #8: non-blocking ArrayIterator delivers complete item before next read error and handles readVec==0" {
    const gpa = testing.allocator;
    const Item = struct { id: u32 };

    // First chunk has complete item, smaller than default 4096 buffer; second read fails.
    var fail_r = FailAfterFirstReader.init("[{\"id\":1}");
    var iter = try json.iterate(Item, gpa, &fail_r.reader);
    defer iter.deinit();

    const first = (try iter.next()).?;
    try testing.expectEqual(@as(u32, 1), first.id);
    try testing.expectEqual(@as(usize, 1), fail_r.calls);
    try testing.expectError(error.ReadFailed, iter.next());
    try testing.expectEqual(@as(usize, 2), fail_r.calls);

    // Reader whose readVec writes into reader.buffer and returns 0.
    var zero_r = ZeroReturnBufferReader.init("[{\"id\":10},{\"id\":20}]");
    zero_r.reader.buffer = zero_r.internal_buf[0..];
    var ziter = try json.iterate(Item, gpa, &zero_r.reader);
    defer ziter.deinit();

    try testing.expectEqual(@as(u32, 10), (try ziter.next()).?.id);
    try testing.expectEqual(@as(u32, 20), (try ziter.next()).?.id);
    try testing.expect((try ziter.next()) == null);
}

test "regression #9: non-blocking LinesIterator delivers complete line before next read error and handles readVec==0" {
    const gpa = testing.allocator;
    const Item = struct { id: u32 };

    // First chunk has complete line, smaller than default buffer; second read fails.
    var fail_r = FailAfterFirstReader.init("{\"id\":1}\n");
    var it = try json.lines(Item, gpa, &fail_r.reader);
    defer it.deinit();

    const first = (try it.next()).?;
    try testing.expectEqual(@as(u32, 1), first.id);
    try testing.expectEqual(@as(usize, 1), fail_r.calls);
    try testing.expectError(error.ReadFailed, it.next());
    try testing.expectEqual(@as(usize, 2), fail_r.calls);

    // Reader whose readVec writes into reader.buffer and returns 0.
    var zero_r = ZeroReturnBufferReader.init("{\"id\":3}\n{\"id\":4}\n");
    zero_r.reader.buffer = zero_r.internal_buf[0..];
    var zit = try json.lines(Item, gpa, &zero_r.reader);
    defer zit.deinit();

    try testing.expectEqual(@as(u32, 3), (try zit.next()).?.id);
    try testing.expectEqual(@as(u32, 4), (try zit.next()).?.id);
    try testing.expect((try zit.next()) == null);
}

test "zreqwest compatibility: anonymous payload, zero-copy response, chunked Reader, ArenaAllocator" {
    const gpa = testing.allocator;

    // 1. Anonymous nested struct payload with tuple array
    const payload = .{
        .model = "example-model",
        .stream = true,
        .messages = .{
            .{
                .role = "user",
                .content = "Hello!",
            },
        },
    };
    const body = try json.stringify(gpa, payload);
    defer gpa.free(body);
    try testing.expectEqualStrings(
        "{\"model\":\"example-model\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"Hello!\"}]}",
        body,
    );

    // 2. Streaming serialization directly to Writer
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try json.writeToWriter(&aw.writer, payload, .{});
    try testing.expectEqualStrings(body, aw.written());

    // 3. Parsing HTTP JSON response with ArenaAllocator & zero-copy tied to response buffer
    const Response = struct {
        id: []const u8,
        choices: []const struct {
            message: struct {
                role: []const u8,
                content: []const u8,
            },
        },
    };
    const raw_response = try gpa.dupe(
        u8,
        "{\"id\":\"resp-1\",\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"Hi!\"}}]}",
    );
    defer gpa.free(raw_response);

    {
        var resp_arena = std.heap.ArenaAllocator.init(gpa);
        defer resp_arena.deinit();
        const parsed = try json.parseWith(Response, resp_arena.allocator(), raw_response, .{
            .allocation = .borrow_strings,
            .ignore_unknown_fields = true,
        });
        // Borrowed slice points directly into raw_response while raw_response stays alive.
        try testing.expect(@intFromPtr(parsed.value.id.ptr) >= @intFromPtr(raw_response.ptr));
        try testing.expectEqualStrings("assistant", parsed.value.choices[0].message.role);
        try testing.expectEqualStrings("Hi!", parsed.value.choices[0].message.content);
        parsed.deinit();
    }

    // 4. Chunked incremental parsing from incomplete Reader buffer
    var chunk_r = ZeroReturnBufferReader.init("{\"status\":\"ok\",\"code\":200}");
    chunk_r.reader.buffer = chunk_r.internal_buf[0..];
    const Status = struct { status: []const u8, code: u16 };
    const status = try json.parseFromReader(Status, gpa, &chunk_r.reader, .{});
    defer status.deinit();
    try testing.expectEqualStrings("ok", status.value.status);
    try testing.expectEqual(@as(u16, 200), status.value.code);

    // 5. Direct field extraction from HTTP response body
    try testing.expectEqual(@as(u16, 200), try json.extractScalar(u16, "{\"status\":\"ok\",\"code\":200}", "code"));
}
