const std = @import("std");
const testing = std.testing;
const json = @import("json");

const User = struct {
    name: []const u8,
    age: u8,
    admin: bool = false,
    email: ?[]const u8 = null,
};

const Config = struct {
    server: struct {
        host: []const u8,
        port: u16 = 8080,
    },
    debug: bool = false,
    users: []User,
    token: ?[]const u8 = null,
};

const Role = enum {
    guest,
    member,
    admin,
};

const ExtStatus = enum(u16) {
    ok = 200,
    not_found = 404,
    _,
};

const Event = union(enum) {
    ping,
    message: []const u8,
    resize: struct { w: u32, h: u32 },
};

const CustomMetaStruct = struct {
    user_name: []const u8,
    secret: []const u8 = "hidden",
    cached: i32 = 99,
    note: ?[]const u8 = null,
    retries: u8 = 3,

    pub const json_fields = .{
        .user_name = .{ .rename = "userName" },
        .secret = .{ .skip_serialize = true },
        .cached = .{ .skip = true },
        .note = .{ .skip_null = true },
        .retries = .{ .skip_default = true },
    };
};

const CustomHookType = struct {
    x: i32,
    y: i32,

    pub fn jsonStringify(self: CustomHookType, jw: anytype) json.StringifyError!void {
        try jw.beginArray();
        try jw.writeInt(self.x);
        try jw.writeInt(self.y);
        try jw.endArray();
    }

    pub fn jsonParse(allocator: std.mem.Allocator, parser: *json.Parser, options: json.ParseOptions) json.ParseError!CustomHookType {
        _ = allocator;
        _ = options;
        const b = try parser.peekByte() orelse return error.UnexpectedEof;
        if (b != '[') return error.TypeMismatch;
        parser.pos += 1;
        _ = try parser.peekByte();
        const x = try json.Parser.parseNumberToInt(i32, try parser.scanNumber());
        _ = try parser.peekByte();
        if (parser.pos >= parser.input.len or parser.input[parser.pos] != ',') return error.SyntaxError;
        parser.pos += 1;
        _ = try parser.peekByte();
        const y = try json.Parser.parseNumberToInt(i32, try parser.scanNumber());
        if ((try parser.peekByte()) != ']') return error.SyntaxError;
        parser.pos += 1;
        return .{ .x = x, .y = y };
    }
};

const CustomFromValueType = struct {
    raw: i64,

    pub fn jsonParseFromValue(allocator: std.mem.Allocator, value: json.Value, options: json.ParseOptions) json.ParseError!CustomFromValueType {
        _ = allocator;
        _ = options;
        if (value == .integer) return .{ .raw = value.integer };
        if (value == .string) {
            const parsed = std.fmt.parseInt(i64, value.string, 10) catch return error.InvalidNumber;
            return .{ .raw = parsed };
        }
        return error.TypeMismatch;
    }
};

// =============================================================================
// 1. Basic & nested struct parsing / serialization
// =============================================================================

test "basic user parse and stringify" {
    const gpa = testing.allocator;
    const source =
        \\{"name":"Alice","age":30}
    ;
    const parsed = try json.parse(User, gpa, source);
    defer parsed.deinit();

    try testing.expectEqualStrings("Alice", parsed.value.name);
    try testing.expectEqual(@as(u8, 30), parsed.value.age);
    try testing.expectEqual(false, parsed.value.admin);
    try testing.expectEqual(@as(?[]const u8, null), parsed.value.email);

    const out = try json.stringify(gpa, parsed.value);
    defer gpa.free(out);
    try testing.expectEqualStrings(
        \\{"name":"Alice","age":30,"admin":false,"email":null}
    , out);
}

test "nested config round-trip with defaults and optionals" {
    const gpa = testing.allocator;
    const source =
        \\{
        \\  "server": { "host": "127.0.0.1" },
        \\  "users": [
        \\    { "name": "Max", "age": 18, "admin": true, "email": "max@example.com" },
        \\    { "name": "Bob", "age": 25 }
        \\  ],
        \\  "token": null
        \\}
    ;
    const cfg = try json.parse(Config, gpa, source);
    defer cfg.deinit();

    try testing.expectEqualStrings("127.0.0.1", cfg.value.server.host);
    try testing.expectEqual(@as(u16, 8080), cfg.value.server.port);
    try testing.expect(!cfg.value.debug);
    try testing.expectEqual(@as(usize, 2), cfg.value.users.len);
    try testing.expectEqualStrings("max@example.com", cfg.value.users[0].email.?);
    try testing.expect(cfg.value.users[1].email == null);
    try testing.expect(cfg.value.token == null);

    // Pretty round-trip
    const pretty = try json.stringifyPretty(gpa, cfg.value);
    defer gpa.free(pretty);

    const cfg2 = try json.parse(Config, gpa, pretty);
    defer cfg2.deinit();
    try testing.expectEqualStrings(cfg.value.server.host, cfg2.value.server.host);
    try testing.expectEqual(cfg.value.server.port, cfg2.value.server.port);
    try testing.expectEqual(cfg.value.users.len, cfg2.value.users.len);
    try testing.expectEqualStrings(cfg.value.users[0].name, cfg2.value.users[0].name);
}

test "anonymous struct, tuples, vectors, arrays, pointers, sentinel strings" {
    const gpa = testing.allocator;
    const Complex = struct {
        pair: struct { i32, []const u8 },
        vec: @Vector(3, f32),
        fixed_str: [4]u8,
        fixed_arr: [3]u16,
        cstr: [:0]const u8,
        boxed: *const i64,
        bytes: []u8,
    };

    const src =
        \\{
        \\  "pair": [42, "ok"],
        \\  "vec": [1.5, 2.0, -3.5],
        \\  "fixed_str": "abcd",
        \\  "fixed_arr": [1, 2, 3],
        \\  "cstr": "hi!",
        \\  "boxed": -9999999999,
        \\  "bytes": "mutable"
        \\}
    ;
    const parsed = try json.parse(Complex, gpa, src);
    defer parsed.deinit();

    try testing.expectEqual(@as(i32, 42), parsed.value.pair[0]);
    try testing.expectEqualStrings("ok", parsed.value.pair[1]);
    try testing.expectEqual(@as(f32, 1.5), parsed.value.vec[0]);
    try testing.expectEqualStrings("abcd", &parsed.value.fixed_str);
    try testing.expectEqualSlices(u16, &.{ 1, 2, 3 }, &parsed.value.fixed_arr);
    try testing.expectEqualStrings("hi!", parsed.value.cstr);
    try testing.expectEqual(@as(u8, 0), parsed.value.cstr[parsed.value.cstr.len]);
    try testing.expectEqual(@as(i64, -9999999999), parsed.value.boxed.*);
    try testing.expectEqualStrings("mutable", parsed.value.bytes);

    // Anonymous literal serialization
    const anon_str = try json.stringify(gpa, .{ .x = 1, .y = "two", .z = true });
    defer gpa.free(anon_str);
    try testing.expectEqualStrings("{\"x\":1,\"y\":\"two\",\"z\":true}", anon_str);

    // Sentinel pointer string serialization
    const c_ptr: [*:0]const u8 = "hello";
    const c_str = try json.stringify(gpa, c_ptr);
    defer gpa.free(c_str);
    try testing.expectEqualStrings("\"hello\"", c_str);
}

test "enums and tagged unions" {
    const gpa = testing.allocator;

    const r = try json.parse(Role, gpa, "\"admin\"");
    defer r.deinit();
    try testing.expectEqual(Role.admin, r.value);

    const r_int = try json.parse(Role, gpa, "1");
    defer r_int.deinit();
    try testing.expectEqual(Role.member, r_int.value);

    const s_int = try json.stringifyWithOptions(gpa, Role.admin, .{ .enum_format = .integer });
    defer gpa.free(s_int);
    try testing.expectEqualStrings("2", s_int);

    const ext = try json.parse(ExtStatus, gpa, "201");
    defer ext.deinit();
    try testing.expectEqual(@as(u16, 201), @backingInt(ext.value));
    const ext_json = try json.stringify(gpa, ext.value);
    defer gpa.free(ext_json);
    try testing.expectEqualStrings("201", ext_json);

    const events_src =
        \\[{"ping":{}},{"message":"hi"},{"resize":{"w":800,"h":600}}]
    ;
    const events = try json.parse([]Event, gpa, events_src);
    defer events.deinit();
    try testing.expectEqual(@as(usize, 3), events.value.len);
    try testing.expect(events.value[0] == .ping);
    try testing.expectEqualStrings("hi", events.value[1].message);
    try testing.expectEqual(@as(u32, 800), events.value[2].resize.w);

    const events_out = try json.stringify(gpa, events.value);
    defer gpa.free(events_out);
    try testing.expectEqualStrings(events_src, events_out);
}

test "standard collections: ArrayList, StringHashMapUnmanaged, StringArrayHashMapUnmanaged" {
    const gpa = testing.allocator;
    const Holder = struct {
        list: std.ArrayList(i32),
        map: std.StringHashMapUnmanaged(u32),
        omap: std.StringArrayHashMapUnmanaged([]const u8),
    };
    const src =
        \\{
        \\  "list": [10, 20, 30],
        \\  "map": {"b": 2, "a": 1},
        \\  "omap": {"first": "1st", "second": "2nd"}
        \\}
    ;
    const parsed = try json.parse(Holder, gpa, src);
    defer parsed.deinit();

    try testing.expectEqualSlices(i32, &.{ 10, 20, 30 }, parsed.value.list.items);
    try testing.expectEqual(@as(u32, 1), parsed.value.map.get("a").?);
    try testing.expectEqual(@as(u32, 2), parsed.value.map.get("b").?);
    try testing.expectEqualStrings("1st", parsed.value.omap.get("first").?);

    const sorted_out = try json.stringifyWithOptions(gpa, parsed.value, .{ .sort_keys = true });
    defer gpa.free(sorted_out);
    try testing.expectEqualStrings(
        \\{"list":[10,20,30],"map":{"a":1,"b":2},"omap":{"first":"1st","second":"2nd"}}
    , sorted_out);
}

test "json_fields rename, skip, skip_null, skip_default, sort_keys" {
    const gpa = testing.allocator;

    const val: CustomMetaStruct = .{
        .user_name = "Alice",
        .secret = "top-secret",
        .cached = 123,
        .note = null,
        .retries = 3,
    };
    const out = try json.stringify(gpa, val);
    defer gpa.free(out);
    try testing.expectEqualStrings("{\"userName\":\"Alice\"}", out);

    const parsed = try json.parse(CustomMetaStruct, gpa, "{\"userName\":\"Bob\",\"secret\":\"pw\",\"note\":\"hi\",\"retries\":5}");
    defer parsed.deinit();
    try testing.expectEqualStrings("Bob", parsed.value.user_name);
    try testing.expectEqualStrings("pw", parsed.value.secret);
    try testing.expectEqual(@as(i32, 99), parsed.value.cached); // skipped -> kept default
    try testing.expectEqualStrings("hi", parsed.value.note.?);
    try testing.expectEqual(@as(u8, 5), parsed.value.retries);

    // Explicit global skip_null & skip_default & sort_keys
    const S = struct {
        zeta: i32 = 10,
        alpha: ?[]const u8 = null,
        beta: bool = false,
    };
    const s_out = try json.stringifyWithOptions(gpa, S{ .zeta = 20 }, .{
        .skip_null = true,
        .skip_default = true,
        .sort_keys = true,
    });
    defer gpa.free(s_out);
    try testing.expectEqualStrings("{\"zeta\":20}", s_out);
}

test "custom jsonStringify, jsonParse, and jsonParseFromValue" {
    const gpa = testing.allocator;

    const p = try json.parse(CustomHookType, gpa, "[10, -20]");
    defer p.deinit();
    try testing.expectEqual(@as(i32, 10), p.value.x);
    try testing.expectEqual(@as(i32, -20), p.value.y);

    const s = try json.stringify(gpa, p.value);
    defer gpa.free(s);
    try testing.expectEqualStrings("[10,-20]", s);

    const fv1 = try json.parse(CustomFromValueType, gpa, "123");
    defer fv1.deinit();
    try testing.expectEqual(@as(i64, 123), fv1.value.raw);

    const fv2 = try json.parse(CustomFromValueType, gpa, "\"456\"");
    defer fv2.deinit();
    try testing.expectEqual(@as(i64, 456), fv2.value.raw);
}

test "safe copy_strings vs zero-copy borrow_strings" {
    const gpa = testing.allocator;
    const raw = "{\"name\":\"Alice\",\"age\":22}";
    const buf = try gpa.dupe(u8, raw);

    // Safe mode: input can be freed immediately.
    const safe_parsed = try json.parse(User, gpa, buf);
    defer safe_parsed.deinit();
    gpa.free(buf);
    try testing.expectEqualStrings("Alice", safe_parsed.value.name);

    // Zero-copy mode: string slice points straight into input buffer.
    const borrowed = try json.parseWithOptions(User, gpa, raw, .{ .allocation = .borrow_strings });
    defer borrowed.deinit();
    const expected_ptr = raw.ptr + std.mem.indexOf(u8, raw, "Alice").?;
    try testing.expectEqual(expected_ptr, borrowed.value.name.ptr);
}

// =============================================================================
// 2. Dynamic JSON, paths, merge, clone, equality, conversion
// =============================================================================

test "dynamic Document API, mutation, and path navigation" {
    const gpa = testing.allocator;
    const src =
        \\{
        \\  "name": "Alice",
        \\  "age": 20,
        \\  "server": { "host": "localhost", "port": 8080 },
        \\  "users": [ { "name": "First" }, { "name": "Second" } ],
        \\  "a.b": { "k[0]": "special" }
        \\}
    ;
    var doc = try json.parseValue(gpa, src);
    defer doc.deinit();

    try testing.expectEqualStrings("Alice", try doc.getString("name"));
    try testing.expectEqual(@as(u8, 20), try doc.getInt(u8, "age"));
    try testing.expectEqualStrings("fallback", doc.getStringOr("missing", "fallback"));
    try testing.expectEqual(@as(u16, 9000), doc.getIntOr(u16, "missing", 9000));
    try testing.expect(doc.has("name"));
    try testing.expect(!doc.has("email"));

    // Path reads including nested arrays & escaped / quoted special keys.
    try testing.expectEqualStrings("localhost", try doc.getPathString("server.host"));
    try testing.expectEqualStrings("First", try doc.getPathString("users[0].name"));
    try testing.expectEqualStrings("special", try doc.getPathString("a\\.b[\"k[0]\"]"));
    try testing.expect(doc.hasPath("users[1].name"));
    try testing.expect(!doc.hasPath("users[5].name"));

    // Mutations using temporary key/value buffers to confirm ownership duplication.
    const tmp_val = try gpa.dupe(u8, "Max");
    try doc.set("name", tmp_val);
    gpa.free(tmp_val);
    try doc.set("age", 18);
    try doc.setPath("server.port", 3000);
    try doc.setPath("deep.nested.flag", true);
    try testing.expect(doc.remove("users"));

    try testing.expectEqualStrings("Max", try doc.getString("name"));
    try testing.expectEqual(@as(u8, 18), try doc.getInt(u8, "age"));
    try testing.expectEqual(@as(u16, 3000), try doc.getPathInt(u16, "server.port"));
    try testing.expectEqual(true, try doc.getPathBool("deep.nested.flag"));
    try testing.expect(!doc.has("users"));
}

test "dynamic Document programmatic creation, array ops, merge, clone, eql" {
    const gpa = testing.allocator;

    var base = try json.parseValue(gpa, "{\"a\":1,\"nested\":{\"x\":10,\"y\":20},\"arr\":[1,2]}");
    defer base.deinit();
    var overlay = try json.parseValue(gpa, "{\"b\":2,\"nested\":{\"y\":99,\"z\":30},\"arr\":[3]}");
    defer overlay.deinit();

    // Non-mutating merge with array replace.
    const merged_rep = try json.merge(gpa, base.root, overlay.root, .{ .recursive = true, .arrays = .replace });
    defer merged_rep.deinit();
    try testing.expectEqual(@as(i32, 1), try merged_rep.getInt(i32, "a"));
    try testing.expectEqual(@as(i32, 2), try merged_rep.getInt(i32, "b"));
    try testing.expectEqual(@as(i32, 99), try merged_rep.getPathInt(i32, "nested.y"));
    try testing.expectEqual(@as(usize, 1), (try merged_rep.getArray("arr")).items.len);

    // Array append merge.
    const merged_app = try json.merge(gpa, base.root, overlay.root, .{ .recursive = true, .arrays = .append });
    defer merged_app.deinit();
    try testing.expectEqual(@as(usize, 3), (try merged_app.getArray("arr")).items.len);

    // Deep clone independence.
    var copy = try json.clone(gpa, merged_rep.root);
    defer copy.deinit();
    try testing.expect(json.eql(merged_rep.root, copy.root));
    try copy.set("a", 999);
    try testing.expect(!json.eql(merged_rep.root, copy.root));

    // Order-independent object equality.
    const o1 = try json.parseValue(gpa, "{\"a\":1,\"b\":42.0}");
    defer o1.deinit();
    const o2 = try json.parseValue(gpa, "{\"b\":42,\"a\":1.0}");
    defer o2.deinit();
    try testing.expect(o1.eql(o2));

    // Conversion struct <-> Value.
    const u: User = .{ .name = "Elena", .age = 27, .admin = true };
    const doc = try json.toValue(gpa, u);
    defer doc.deinit();
    const back = try json.fromValue(User, gpa, doc.root, .{});
    defer back.deinit();
    try testing.expectEqualStrings("Elena", back.value.name);
    try testing.expectEqual(@as(u8, 27), back.value.age);
    try testing.expect(back.value.admin);
}

// =============================================================================
// 3. RFC 8259 correctness, Unicode, numbers, extensions, format/minify, Reader/Writer
// =============================================================================

test "Unicode escapes, surrogate pairs, and invalid UTF-8" {
    const gpa = testing.allocator;

    const s1 = try json.parse([]const u8, gpa, "\"Привет \\u041c\\u0438\\u0440 \\uD83D\\uDE00 中文\"");
    defer s1.deinit();
    try testing.expectEqualStrings("Привет Мир 😀 中文", s1.value);

    const escaped = try json.stringifyWithOptions(gpa, "😀", .{ .escape_unicode = true });
    defer gpa.free(escaped);
    try testing.expectEqualStrings("\"\\ud83d\\ude00\"", escaped);

    // Lone surrogates must fail.
    try testing.expectError(error.InvalidSurrogate, json.parse([]const u8, gpa, "\"\\uD83D\""));
    try testing.expectError(error.InvalidSurrogate, json.parse([]const u8, gpa, "\"\\uDE00\""));
    try testing.expectError(error.InvalidSurrogate, json.parse([]const u8, gpa, "\"\\uD83D\\u0041\""));
    try testing.expectError(error.InvalidUtf8, json.parse([]const u8, gpa, "\"\x80\xff\""));
}

test "numeric edge cases and precision preservation" {
    const gpa = testing.allocator;

    // Large integer > i64 preserved as number_string in dynamic Value.
    const big_doc = try json.parseValue(gpa, "{\"big\": 18446744073709551615, \"i64min\": -9223372036854775808, \"i64max\": 9223372036854775807}");
    defer big_doc.deinit();
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), try big_doc.getInt(u64, "big"));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), try big_doc.getInt(i64, "i64min"));
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), try big_doc.getInt(i64, "i64max"));
    try testing.expectEqual(json.ValueType.number_string, big_doc.get("big").?.getType());

    // Exact i128/u128 round-trip.
    const u128_max = std.math.maxInt(u128);
    const u128_str = try json.stringify(gpa, u128_max);
    defer gpa.free(u128_str);
    const u128_parsed = try json.parse(u128, gpa, u128_str);
    defer u128_parsed.deinit();
    try testing.expectEqual(u128_max, u128_parsed.value);

    // Reject NaN/Infinity on serialize.
    try testing.expectError(error.InvalidFloat, json.stringify(gpa, std.math.nan(f64)));
    try testing.expectError(error.InvalidFloat, json.stringify(gpa, std.math.inf(f64)));

    // Strict integer overflow & type mismatch.
    try testing.expectError(error.Overflow, json.parse(u8, gpa, "256"));
    try testing.expectError(error.Overflow, json.parse(u8, gpa, "-1"));
    try testing.expectError(error.TypeMismatch, json.parse(u8, gpa, "\"42\""));
    try testing.expectError(error.TypeMismatch, json.parse(u8, gpa, "3.14"));
}

test "comments, trailing commas, duplicate keys, max depth, format and minify" {
    const gpa = testing.allocator;
    const jsonc =
        \\{
        \\  // line comment
        \\  "name": "Max", /* block comment */
        \\  "age": 18,
        \\}
    ;
    try testing.expect(!json.isValid(jsonc));
    const p = try json.parseWithOptions(User, gpa, jsonc, .{
        .allow_comments = true,
        .allow_trailing_commas = true,
    });
    defer p.deinit();
    try testing.expectEqualStrings("Max", p.value.name);

    // Duplicate keys policy.
    const dup = "{\"a\": 1, \"a\": 2}";
    try testing.expectError(error.DuplicateKey, json.parseValue(gpa, dup));
    const dup_first = try json.parseValueWithOptions(gpa, dup, .{ .duplicate_keys = .use_first });
    defer dup_first.deinit();
    try testing.expectEqual(@as(i32, 1), try dup_first.getInt(i32, "a"));
    const dup_last = try json.parseValueWithOptions(gpa, dup, .{ .duplicate_keys = .use_last });
    defer dup_last.deinit();
    try testing.expectEqual(@as(i32, 2), try dup_last.getInt(i32, "a"));

    // Max depth enforcement.
    try testing.expectError(error.MaxDepthExceeded, json.validate("[[[[1]]]]", .{ .max_depth = 3 }));

    // Format and minify.
    const min = try json.minify(gpa, " { \"b\" : 2 , \"a\" : [ 1 , 2 ] } ");
    defer gpa.free(min);
    try testing.expectEqualStrings("{\"b\":2,\"a\":[1,2]}", min);

    const fmt_sorted = try json.format(gpa, min, .{ .pretty = true, .indent_size = 2, .sort_keys = true });
    defer gpa.free(fmt_sorted);
    try testing.expectEqualStrings(
        \\{
        \\  "a": [
        \\    1,
        \\    2
        \\  ],
        \\  "b": 2
        \\}
    , fmt_sorted);
}

test "Reader, Writer, and std.fmt adapter" {
    const gpa = testing.allocator;
    const src = "{\"name\":\"Stream\",\"age\":42}";
    var r: std.Io.Reader = .fixed(src);

    const parsed = try json.parseFromReader(User, gpa, &r, .{ .max_size = 1024 });
    defer parsed.deinit();
    try testing.expectEqualStrings("Stream", parsed.value.name);

    var r2: std.Io.Reader = .fixed(src);
    try testing.expectError(error.MaxSizeExceeded, json.parseValueFromReader(gpa, &r2, .{ .max_size = 8 }));

    var out_buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out_buf);
    try json.writeToWriter(&w, parsed.value, .{});
    try testing.expectEqualStrings("{\"name\":\"Stream\",\"age\":42,\"admin\":false,\"email\":null}", w.buffered());

    w.end = 0;
    try w.print("{f}", .{json.fmt(.{ .ok = true }, .{})});
    try testing.expectEqualStrings("{\"ok\":true}", w.buffered());
}

// =============================================================================
// 4. Diagnostics
// =============================================================================

test "rich diagnostics report file, line, column, path, expected and actual types" {
    const gpa = testing.allocator;
    const src =
        \\{
        \\  "server": { "host": "localhost" },
        \\  "users": [
        \\    { "name": "A", "age": 10 },
        \\    { "name": "B", "age": 20 },
        \\    { "name": "C", "age": "wrong" }
        \\  ]
        \\}
    ;
    var diag: json.Diagnostics = .{};
    const res = json.parseWithOptions(Config, gpa, src, .{
        .diagnostics = &diag,
        .source_name = "config.json",
    });
    try testing.expectError(error.TypeMismatch, res);
    try testing.expectEqual(json.ErrorKind.type_mismatch, diag.error_kind);
    try testing.expectEqual(@as(usize, 6), diag.line);
    try testing.expectEqual(@as(usize, 27), diag.column);
    try testing.expectEqualStrings("users[2].age", diag.path());
    try testing.expectEqualStrings("u8", diag.expected_type.?);
    try testing.expectEqual(json.ValueKind.string, diag.actual_kind);

    const text = try diag.formatAlloc(gpa);
    defer gpa.free(text);
    try testing.expectEqualStrings(
        "config.json:6:27\nTypeMismatch at users[2].age\nExpected u8, found string.",
        text,
    );
}

// =============================================================================
// 5. File I/O, atomic preservation, loadOrDefault, loadOrCreate
// =============================================================================

test "file load, save, savePretty, loadOrDefault, loadOrCreate" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const default_user: User = .{ .name = "Guest", .age = 18, .admin = false, .email = null };

    // loadOrDefault on missing file returns cloned default and does not create file.
    const d1 = try json.loadOrDefaultWithOptions(User, gpa, io, "missing.json", default_user, .{ .dir = tmp.dir });
    defer d1.deinit();
    try testing.expectEqualStrings("Guest", d1.value.name);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "missing.json", .{}));

    // loadOrCreate on missing file creates it and returns cloned default.
    const c1 = try json.loadOrCreateWithOptions(
        User,
        gpa,
        io,
        "user.json",
        default_user,
        .{ .dir = tmp.dir },
        .{ .dir = tmp.dir, .stringify = .{ .pretty = true } },
    );
    defer c1.deinit();
    try testing.expectEqualStrings("Guest", c1.value.name);

    // Reload via loadWithOptions.
    const loaded = try json.loadWithOptions(User, gpa, io, "user.json", .{ .dir = tmp.dir });
    defer loaded.deinit();
    try testing.expectEqualStrings("Guest", loaded.value.name);

    // Save pretty update & enforce max_file_size.
    try json.saveWithOptions(io, "user.json", User{ .name = "Admin", .age = 40, .admin = true }, .{
        .dir = tmp.dir,
        .stringify = .{ .pretty = true },
    });
    const reloaded = try json.loadWithOptions(User, gpa, io, "user.json", .{ .dir = tmp.dir });
    defer reloaded.deinit();
    try testing.expectEqualStrings("Admin", reloaded.value.name);
    try testing.expect(reloaded.value.admin);
    try testing.expectError(error.MaxSizeExceeded, json.loadWithOptions(User, gpa, io, "user.json", .{
        .dir = tmp.dir,
        .max_file_size = 5,
    }));

    // Corrupted file MUST NOT be swallowed or overwritten by loadOrDefault / loadOrCreate!
    const bad_json = "{not valid json";
    try tmp.dir.writeFile(io, .{ .sub_path = "corrupt.json", .data = bad_json });
    try testing.expectError(error.SyntaxError, json.loadOrDefaultWithOptions(User, gpa, io, "corrupt.json", default_user, .{ .dir = tmp.dir }));
    try testing.expectError(error.SyntaxError, json.loadOrCreateWithOptions(
        User,
        gpa,
        io,
        "corrupt.json",
        default_user,
        .{ .dir = tmp.dir },
        .{ .dir = tmp.dir },
    ));
    const still_bad = try tmp.dir.readFileAlloc(io, "corrupt.json", gpa, .limited(1024));
    defer gpa.free(still_bad);
    try testing.expectEqualStrings(bad_json, still_bad);
}

test "atomic save preserves existing file when serialization fails mid-stream" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const original = "{\"ok\":true}";
    try tmp.dir.writeFile(io, .{ .sub_path = "target.json", .data = original });

    const FailingWriter = struct {
        bad: f64 = std.math.nan(f64),
    };
    try testing.expectError(error.InvalidFloat, json.saveWithOptions(io, "target.json", FailingWriter{}, .{
        .dir = tmp.dir,
        .atomic = true,
    }));

    const after = try tmp.dir.readFileAlloc(io, "target.json", gpa, .limited(1024));
    defer gpa.free(after);
    try testing.expectEqualStrings(original, after);
}

// =============================================================================
// 6. Allocation failure tests & multi-threading
// =============================================================================

test "OOM safety across parse, parseValue, stringify, clone, merge, setPath" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            const src =
                \\{"name":"Alice","age":30,"tags":["a","b"],"nested":{"x":1,"y":2}}
            ;
            var doc = try json.parseValue(gpa, src);
            defer doc.deinit();

            try doc.set("added", "hello");
            try doc.setPath("deep.path.key", 123);

            var cloned = try json.clone(gpa, doc.root);
            defer cloned.deinit();

            const out = try json.stringifyPretty(gpa, cloned.root);
            defer gpa.free(out);

            var overlay = try json.parseValue(gpa, "{\"nested\":{\"z\":3}}");
            defer overlay.deinit();

            const merged = try json.merge(gpa, doc.root, overlay.root, .{});
            defer merged.deinit();

            const formatted = try json.format(gpa, src, .{ .pretty = true });
            defer gpa.free(formatted);

            const minified = try json.minify(gpa, formatted);
            defer gpa.free(minified);

            const user = try json.parse(User, gpa, "{\"name\":\"Bob\",\"age\":22}");
            defer user.deinit();
        }
    }.run, .{});
}

test "concurrent independent thread usage" {
    const Worker = struct {
        fn run(gpa: std.mem.Allocator, id: usize) !void {
            var buf: [128]u8 = undefined;
            const src = try std.fmt.bufPrint(&buf, "{{\"name\":\"user-{d}\",\"age\":{d}}}", .{ id, id % 100 });
            for (0..50) |_| {
                const u = try json.parse(User, gpa, src);
                defer u.deinit();
                const out = try json.stringify(gpa, u.value);
                defer gpa.free(out);
                if (!json.isValid(out)) return error.InvalidOutput;
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ testing.allocator, i });
    }
    for (threads) |t| {
        t.join();
    }
}

// =============================================================================
// 7. Fuzz test
// =============================================================================

test "fuzz parser, validator, and minify" {
    try testing.fuzz({}, fuzzOne, .{
        .corpus = &.{
            "{}",
            "[]",
            "{\"name\":\"Max\",\"age\":18}",
            "[1, -0, 3.14e+2, true, false, null, \"\\uD83D\\uDE00\"]",
            "{\"a\":{\"b\":{\"c\":[]}}}",
            "{bad",
            "\"\\uD800",
        },
    });
}

fn fuzzOne(_: void, smith: *testing.Smith) !void {
    const gpa = testing.allocator;
    var buf: [512]u8 = undefined;
    const len: usize = smith.valueRangeAtMost(u32, 0, @intCast(buf.len));
    smith.bytes(buf[0..len]);
    const input = buf[0..len];

    const valid = json.isValid(input);
    if (json.parseValueWithOptions(gpa, input, .{
        .max_depth = 128,
        .duplicate_keys = .use_last,
    })) |doc| {
        defer doc.deinit();
        if (valid) {
            const out = try doc.stringify(gpa);
            defer gpa.free(out);
            try testing.expect(json.isValid(out));
        }
    } else |_| {}

    if (json.parse(Config, gpa, input)) |cfg| {
        defer cfg.deinit();
    } else |_| {}

    if (json.minify(gpa, input)) |m| {
        defer gpa.free(m);
        try testing.expect(json.isValid(m));
    } else |_| {}
}
