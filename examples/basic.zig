const std = @import("std");
const json = @import("zjson");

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

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_fw.interface;

    const source =
        \\{
        \\  "server": { "host": "127.0.0.1" },
        \\  "users": [
        \\    { "name": "Max", "age": 18, "admin": true },
        \\    { "name": "Elena", "age": 24, "email": "elena@example.com" }
        \\  ]
        \\}
    ;

    if (!json.isValid(source)) {
        try out.writeAll("Invalid JSON!\n");
        try out.flush();
        return;
    }

    const cfg = try json.parse(Config, gpa, source);
    defer cfg.deinit();

    try out.print("Host: {s}:{d}, debug={}, users={d}\n", .{
        cfg.value.server.host,
        cfg.value.server.port,
        cfg.value.debug,
        cfg.value.users.len,
    });

    const compact = try json.stringify(gpa, cfg.value);
    defer gpa.free(compact);
    try out.print("Compact: {s}\n", .{compact});

    const pretty = try json.stringifyWithOptions(gpa, cfg.value, .{
        .pretty = true,
        .skip_null = true,
        .sort_keys = true,
    });
    defer gpa.free(pretty);
    try out.print("Pretty:\n{s}\n", .{pretty});

    try out.flush();
}
