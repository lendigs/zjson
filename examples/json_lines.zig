const std = @import("std");
const json = @import("zjson");

const Metric = struct {
    host: []const u8,
    cpu: u8,
    ram: u8,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_fw.interface;

    // 1. Append compact NDJSON records directly to a file without loading it.
    const path = ".zig-cache/example_metrics.jsonl";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    try json.appendLine(io, path, Metric{ .host = "db-1", .cpu = 31, .ram = 55 });
    try json.appendLine(io, path, Metric{ .host = "db-2", .cpu = 64, .ram = 72 });

    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var file_buf: [1024]u8 = undefined;
    var fr = file.reader(io, &file_buf);

    var it = try json.lines(Metric, gpa, &fr.interface);
    defer it.deinit();

    try out.writeAll("NDJSON file records:\n");
    while (try it.next()) |m| {
        try out.print("  line {d}: {s} cpu={d}% ram={d}%\n", .{ it.line_number, m.host, m.cpu, m.ram });
    }

    // 2. Skipping empty and invalid lines while writing normalized output with writeLine.
    const noisy =
        \\{"host":"app-1","cpu":12,"ram":40}
        \\
        \\{not valid json}
        \\{"host":"app-2","cpu":55,"ram":68}
    ;
    var noisy_r: std.Io.Reader = .fixed(noisy);
    var tolerant = try json.linesWith(Metric, gpa, &noisy_r, .{
        .empty_lines = .skip,
        .on_invalid_line = .skip,
    });
    defer tolerant.deinit();

    try out.writeAll("Normalized output:\n");
    while (try tolerant.next()) |m| {
        try json.writeLine(out, m);
    }
    try out.print("Skipped invalid lines: {d}\n", .{tolerant.skipped_lines});

    try out.flush();
}
