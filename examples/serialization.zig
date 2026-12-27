const std = @import("std");
const json = @import("zjson");

const Profile = struct {
    user_name: []const u8,
    secret_token: []const u8 = "hidden",
    optional_note: ?[]const u8 = null,
    retries: u8 = 3,

    pub const json_fields = .{
        .user_name = .{ .rename = "username" },
        .secret_token = .{ .skip_serialize = true },
    };
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_fw.interface;

    // 1. Anonymous nested struct payload (e.g., HTTP request body).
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
    try out.print("Anonymous payload: {s}\n", .{body});

    // 2. Field metadata (rename / skip_serialize) + skip_null + skip_default.
    const profile: Profile = .{ .user_name = "max" };
    const profile_json = try json.stringifyWith(gpa, profile, .{
        .skip_null = true,
        .skip_default = true,
    });
    defer gpa.free(profile_json);
    try out.print("Filtered struct:   {s}\n", .{profile_json});

    // 3. Naming strategy conversion (comptime).
    const Settings = struct { max_connections: u16, enable_tls: bool };
    const camel = try json.stringifyWith(gpa, Settings{
        .max_connections = 64,
        .enable_tls = true,
    }, .{ .naming = .camel_case });
    defer gpa.free(camel);
    try out.print("camelCase:         {s}\n", .{camel});

    // 4. Streaming format and minify directly into a Writer.
    try out.writeAll("Streamed writer:   ");
    try json.writeToWriter(&stdout_fw.interface, .{ .ok = true, .count = 3 }, .{});
    try out.writeByte('\n');

    const pretty = try json.format(gpa, body, .{ .pretty = true, .indent_size = 2 });
    defer gpa.free(pretty);
    const mini = try json.minify(gpa, pretty);
    defer gpa.free(mini);
    try out.print("Minified roundtrip:{s}\n", .{mini});

    try out.flush();
}
