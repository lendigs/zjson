const std = @import("std");
const json = @import("zjson");

const AppConfig = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    debug: bool = false,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_fw.interface;

    const path = ".zig-cache/example_app_config.json";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    const default_cfg: AppConfig = .{};

    // Creates file on first run, loads it safely on subsequent runs.
    const cfg = try json.loadOrCreate(AppConfig, gpa, io, path, default_cfg);
    defer cfg.deinit();
    try out.print("Loaded/created: {s}:{d} debug={}\n", .{
        cfg.value.host,
        cfg.value.port,
        cfg.value.debug,
    });

    // Atomically save updated config (pretty-printed).
    try json.savePretty(io, path, AppConfig{
        .host = "0.0.0.0",
        .port = 9000,
        .debug = true,
    });

    const updated = try json.load(AppConfig, gpa, io, path);
    defer updated.deinit();
    try out.print("Reloaded: {s}:{d} debug={}\n", .{
        updated.value.host,
        updated.value.port,
        updated.value.debug,
    });

    try out.flush();
}
