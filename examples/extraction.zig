const std = @import("std");
const json = @import("zjson");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_fw.interface;

    const source =
        \\{
        \\  "version": 3,
        \\  "server": { "host": "127.0.0.1", "port": 8080 },
        \\  "users": [
        \\    { "name": "Max", "role": "admin" },
        \\    { "name": "Elena", "role": "viewer" }
        \\  ],
        \\  "a.b": { "c.d": 42 }
        \\}
    ;

    // 1. Zero-allocation scalar extraction (validates full document by default).
    const port = try json.extractScalar(u16, source, "server.port");

    // 2. Escaped keys with zero heap allocations.
    const escaped = try json.extractScalar(u8, source, "a\\.b.c\\.d");

    // 3. Early exit (stops once target is parsed; trailing bytes are not validated).
    const version = try json.extractScalarWith(u32, source, "version", .{ .validate_full = false });

    // 4. Allocating extraction for strings or nested structs.
    const first_user = try json.extract([]const u8, gpa, source, "users[0].name");
    defer first_user.deinit();

    try out.print("version={d}, port={d}, escaped={d}, first_user={s}\n", .{
        version,
        port,
        escaped,
        first_user.value,
    });

    try out.flush();
}
