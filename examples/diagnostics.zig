const std = @import("std");
const json = @import("zjson");

const Config = struct {
    users: []const struct {
        name: []const u8,
        age: u8,
    },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_fw.interface;

    const bad_source =
        \\{
        \\  "users": [
        \\    { "name": "Alice", "age": 30 },
        \\    { "name": "Bob", "age": 25 },
        \\    { "name": "Max", "age": "eighteen" }
        \\  ]
        \\}
    ;

    var diag: json.Diagnostics = .{};
    const parsed = json.parseWithOptions(Config, gpa, bad_source, .{
        .diagnostics = &diag,
        .source_name = "config.json",
    }) catch |err| {
        try out.print("Caught error.{s}\n{f}\n", .{ @errorName(err), diag });
        try out.flush();
        return;
    };
    defer parsed.deinit();
}
