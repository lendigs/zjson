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

    // 1. Streaming single value from a Reader.
    const single_src = "{\"host\":\"edge-1\",\"cpu\":28,\"ram\":44}";
    var single_r: std.Io.Reader = .fixed(single_src);
    const single = try json.parseFromReader(Metric, gpa, &single_r, .{});
    defer single.deinit();
    try out.print("Single from reader: {s} cpu={d}% ram={d}%\n", .{
        single.value.host,
        single.value.cpu,
        single.value.ram,
    });

    // 2. Streaming array elements (bounded memory).
    const array_source =
        \\[{"host":"web-1","cpu":42,"ram":61},{"host":"web-2","cpu":77,"ram":83}]
    ;
    var arr_reader: std.Io.Reader = .fixed(array_source);
    var arr_it = try json.iterate(Metric, gpa, &arr_reader);
    defer arr_it.deinit();

    var saved: ?json.Parsed(Metric) = null;
    defer if (saved) |s| s.deinit();

    try out.writeAll("Array stream:\n");
    while (try arr_it.next()) |m| {
        try out.print("  {s}: cpu={d}% ram={d}%\n", .{ m.host, m.cpu, m.ram });
        // Detach the first element so it outlives the iterator step.
        if (saved == null) saved = try arr_it.detach(gpa, m);
    }
    if (saved) |s| {
        try out.print("Detached first host: {s}\n", .{s.value.host});
    }

    try out.flush();
}
