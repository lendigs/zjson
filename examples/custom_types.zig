const std = @import("std");
const json = @import("zjson");

const Role = enum { admin, member, guest };

const Event = union(enum) {
    login: struct { user: []const u8 },
    logout,
};

const SemVer = struct {
    major: u16,
    minor: u16,
    patch: u16,

    /// Custom JSON serialization as a `"major.minor.patch"` string.
    pub fn jsonStringify(self: SemVer, jw: anytype) json.StringifyError!void {
        var buf: [32]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}.{d}.{d}", .{ self.major, self.minor, self.patch }) catch return error.OutOfMemory;
        try jw.writeString(text);
    }

    /// Custom JSON deserialization from a `"major.minor.patch"` string.
    pub fn jsonParse(allocator: std.mem.Allocator, parser: anytype, _: json.ParseOptions) json.ParseError!SemVer {
        const raw = try parser.parseString(allocator, .copy_strings);
        defer allocator.free(raw);
        var parts = std.mem.splitScalar(u8, raw, '.');
        const maj = std.fmt.parseInt(u16, parts.next() orelse return error.InvalidNumber, 10) catch return error.InvalidNumber;
        const min = std.fmt.parseInt(u16, parts.next() orelse return error.InvalidNumber, 10) catch return error.InvalidNumber;
        const pat = std.fmt.parseInt(u16, parts.next() orelse return error.InvalidNumber, 10) catch return error.InvalidNumber;
        if (parts.next() != null) return error.InvalidNumber;
        return .{ .major = maj, .minor = min, .patch = pat };
    }

    /// Custom conversion from dynamic `json.Value`.
    pub fn jsonParseFromValue(_: std.mem.Allocator, value: json.Value, _: json.ParseOptions) json.ParseError!SemVer {
        const raw = value.asString() catch return error.TypeMismatch;
        var parts = std.mem.splitScalar(u8, raw, '.');
        const maj = std.fmt.parseInt(u16, parts.next() orelse return error.InvalidNumber, 10) catch return error.InvalidNumber;
        const min = std.fmt.parseInt(u16, parts.next() orelse return error.InvalidNumber, 10) catch return error.InvalidNumber;
        const pat = std.fmt.parseInt(u16, parts.next() orelse return error.InvalidNumber, 10) catch return error.InvalidNumber;
        if (parts.next() != null) return error.InvalidNumber;
        return .{ .major = maj, .minor = min, .patch = pat };
    }
};

const Release = struct {
    version: SemVer,
    role: Role,
    event: Event,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_fw.interface;

    const input =
        \\{"version":"1.2.3","role":"admin","event":{"login":{"user":"max"}}}
    ;

    // Types with custom jsonParse hooks use validateAsAlloc instead of validateAs.
    try json.validateAsAlloc(Release, gpa, input, .{});

    const rel = try json.parse(Release, gpa, input);
    defer rel.deinit();

    const encoded = try json.stringify(gpa, rel.value);
    defer gpa.free(encoded);

    try out.print("Parsed: {d}.{d}.{d} role={s}\n", .{
        rel.value.version.major,
        rel.value.version.minor,
        rel.value.version.patch,
        @tagName(rel.value.role),
    });
    try out.print("Encoded: {s}\n", .{encoded});

    try out.flush();
}
