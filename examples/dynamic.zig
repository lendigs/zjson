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
        \\  "name": "Alice",
        \\  "age": 20,
        \\  "password": "secret",
        \\  "server": { "host": "localhost", "port": 8080 },
        \\  "users": [ { "name": "Max" }, { "name": "Bob" } ]
        \\}
    ;

    var doc = try json.parseValue(gpa, source);
    defer doc.deinit();

    const name = try doc.getString("name");
    const age = try doc.getInt(u8, "age");
    const first_user = try doc.getPathString("users[0].name");
    try out.print("Before: name={s}, age={d}, first_user={s}\n", .{ name, age, first_user });

    try doc.set("name", "Max");
    try doc.set("age", 18);
    try doc.setPath("server.port", 3000);
    try doc.setPath("features.dark_mode", true);
    _ = doc.remove("password");

    const patch = try json.parseValue(gpa, "{\"server\":{\"host\":\"0.0.0.0\"},\"version\":2}");
    defer patch.deinit();
    try doc.mergeDocument(patch, .{ .recursive = true });

    const rendered = try doc.stringifyPretty(gpa);
    defer gpa.free(rendered);
    try out.print("After:\n{s}\n", .{rendered});

    try out.flush();
}
