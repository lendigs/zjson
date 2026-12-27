const std = @import("std");
const json = @import("zjson");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

const UserRecord = struct {
    id: u32,
    name: []const u8,
    email: []const u8,
    age: u8,
    score: f64,
    active: bool,
    bio: ?[]const u8 = null,
    tags: []const []const u8,
};

const Dataset = struct {
    version: u32,
    service: []const u8,
    users: []const UserRecord,
};

const CountingAllocator = struct {
    child: Allocator,
    alloc_count: usize = 0,
    bytes_allocated: usize = 0,
    live_bytes: usize = 0,
    peak_bytes: usize = 0,

    fn init(child: Allocator) CountingAllocator {
        return .{ .child = child };
    }

    fn reset(self: *CountingAllocator) void {
        self.alloc_count = 0;
        self.bytes_allocated = 0;
        self.live_bytes = 0;
        self.peak_bytes = 0;
    }

    fn allocator(self: *CountingAllocator) Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.alloc_count += 1;
        self.bytes_allocated += len;
        self.live_bytes += len;
        if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        return res;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ok = self.child.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            if (new_len >= memory.len) {
                const delta = new_len - memory.len;
                self.bytes_allocated += delta;
                self.live_bytes += delta;
                if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
            } else {
                self.live_bytes -= memory.len - new_len;
            }
        }
        return ok;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const res = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        if (new_len >= memory.len) {
            const delta = new_len - memory.len;
            self.bytes_allocated += delta;
            self.live_bytes += delta;
            if (self.live_bytes > self.peak_bytes) self.peak_bytes = self.live_bytes;
        } else {
            self.live_bytes -= memory.len - new_len;
        }
        return res;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.live_bytes -= memory.len;
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn buildDatasetJson(allocator: Allocator, user_count: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    const w = &aw.writer;

    try w.writeAll("{\"version\":1,\"service\":\"zjson-bench\",\"users\":[");
    for (0..user_count) |i| {
        if (i > 0) try w.writeByte(',');
        const active = (i % 3) != 0;
        const bio_part: []const u8 = if (i % 2 == 0) "\"Systems programmer working in Zig and C++\"" else "null";
        try w.print(
            "{{\"id\":{d},\"name\":\"User_{d}\",\"email\":\"user{d}@example.com\",\"age\":{d},\"score\":{d}.25,\"active\":{},\"bio\":{s},\"tags\":[\"zig\",\"perf\",\"json\"]}}",
            .{ i, i, i, 18 + (i % 60), 100 + (i % 500), active, bio_part },
        );
    }
    try w.writeAll("]}");
    return aw.toOwnedSlice();
}

fn buildNumbersJson(allocator: Allocator, count: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeByte('[');
    for (0..count) |i| {
        if (i > 0) try aw.writer.writeByte(',');
        try aw.writer.print("{d}", .{i * 37 % 100_000});
    }
    try aw.writer.writeByte(']');
    return aw.toOwnedSlice();
}

fn buildUnicodeEscapeJson(allocator: Allocator, count: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    try aw.writer.writeByte('[');
    for (0..count) |i| {
        if (i > 0) try aw.writer.writeByte(',');
        try aw.writer.writeAll("\"Привет \\\"мир\\\"\\nстрока 🚀 \\u041f\\u0440\\u0438\\u0432\\u0435\\u0442\"");
    }
    try aw.writer.writeByte(']');
    return aw.toOwnedSlice();
}

fn buildDeepJson(allocator: Allocator, depth: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    for (0..depth) |_| try aw.writer.writeAll("{\"a\":");
    try aw.writer.writeAll("42");
    for (0..depth) |_| try aw.writer.writeByte('}');
    return aw.toOwnedSlice();
}

fn buildNdjson(allocator: Allocator, count: usize) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    errdefer aw.deinit();
    for (0..count) |i| {
        try aw.writer.print("{{\"id\":{d},\"name\":\"User_{d}\",\"email\":\"u{d}@x.io\",\"age\":{d},\"score\":{d}.5,\"active\":true,\"tags\":[\"a\",\"b\"]}}\n", .{ i, i, i, 20 + (i % 50), i % 999 });
    }
    return aw.toOwnedSlice();
}

const Stats = struct {
    median_ns: f64,
    min_ns: f64,
    max_ns: f64,
    mb_s: f64,
    allocs: usize,
    total_bytes: usize,
    peak_bytes: usize,
};

fn computeStats(samples: []f64, input_bytes: usize, allocs: usize, total_bytes: usize, peak_bytes: usize) Stats {
    std.mem.sortUnstable(f64, samples, {}, struct {
        fn lt(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.lt);
    const med = samples[samples.len / 2];
    const input_f: f64 = @floatFromInt(input_bytes);
    return .{
        .median_ns = med,
        .min_ns = samples[0],
        .max_ns = samples[samples.len - 1],
        .mb_s = (input_f / med) * 1000.0,
        .allocs = allocs,
        .total_bytes = total_bytes,
        .peak_bytes = peak_bytes,
    };
}

fn printStats(out: *std.Io.Writer, label: []const u8, s: Stats) !void {
    try out.print("| {s:<36} | {d:>9.2} us | {d:>8.2}..{d:<8.2} | {d:>8.1} MB/s | {d:>5} | {d:>11} B | {d:>11} B |\n", .{
        label,
        s.median_ns / 1000.0,
        s.min_ns / 1000.0,
        s.max_ns / 1000.0,
        s.mb_s,
        s.allocs,
        s.total_bytes,
        s.peak_bytes,
    });
}

fn printLatencyStats(out: *std.Io.Writer, label: []const u8, m: [3]f64, allocs: usize, total_bytes: usize, peak_bytes: usize) !void {
    const mops = 1000.0 / m[0];
    try out.print("| {s:<36} | {d:>9.1} ns | {d:>8.1}..{d:<8.1} | {d:>6.2} M op/s | {d:>5} | {d:>11} B | {d:>11} B |\n", .{
        label,
        m[0],
        m[1],
        m[2],
        mops,
        allocs,
        total_bytes,
        peak_bytes,
    });
}

fn printHeader(out: *std.Io.Writer, title: []const u8) !void {
    try out.print("\n### {s}\n\n", .{title});
    try out.writeAll("| Benchmark                            |       Median |     Min..Max (us) |    Throughput | Alloc | Total Alloc B |  Peak Alloc B |\n");
    try out.writeAll("| ------------------------------------ | -----------: | ----------------: | ------------: | ----: | ------------: | ------------: |\n");
}

fn measureLoop(
    io: std.Io,
    runs: usize,
    iters: usize,
    ctx: anytype,
    comptime func: fn (@TypeOf(ctx)) anyerror!void,
) ![3]f64 {
    try func(ctx); // прогрев
    var samples_buf: [15]f64 = undefined;
    const n = @min(runs, samples_buf.len);
    for (0..n) |r| {
        const start = std.Io.Clock.awake.now(io);
        for (0..iters) |_| try func(ctx);
        const elapsed: f64 = @floatFromInt(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
        samples_buf[r] = elapsed / @as(f64, @floatFromInt(iters));
    }
    std.mem.sortUnstable(f64, samples_buf[0..n], {}, struct {
        fn lt(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.lt);
    return .{ samples_buf[n / 2], samples_buf[0], samples_buf[n - 1] };
}

fn runDatasetSuite(
    out: *std.Io.Writer,
    io: std.Io,
    backing: Allocator,
    label: []const u8,
    users: usize,
    iters: usize,
    runs: usize,
) !void {
    const payload = try buildDatasetJson(backing, users);
    defer backing.free(payload);

    var title_buf: [128]u8 = undefined;
    const title = try std.fmt.bufPrint(&title_buf, "{s} ({d} users, {d} B, {d} runs x {d} iters)", .{ label, users, payload.len, runs, iters });
    try printHeader(out, title);

    var counter = CountingAllocator.init(backing);
    const ca = counter.allocator();
    const parsed_sample = try json.parse(Dataset, backing, payload);
    defer parsed_sample.deinit();

    const Ctx = struct { alloc: Allocator, data: []const u8, sample: Dataset };
    const ctx: Ctx = .{ .alloc = backing, .data = payload, .sample = parsed_sample.value };
    const input_f: f64 = @floatFromInt(payload.len);

    // zjson.parse (copy)
    counter.reset();
    (try json.parse(Dataset, ca, payload)).deinit();
    var m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const p = try json.parse(Dataset, c.alloc, c.data);
            std.mem.doNotOptimizeAway(&p.value);
            p.deinit();
        }
    }.f);
    try printStats(out, "zjson.parse (copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // std.json.parseFromSlice (copy)
    counter.reset();
    (try std.json.parseFromSlice(Dataset, ca, payload, .{ .allocate = .alloc_always })).deinit();
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const p = try std.json.parseFromSlice(Dataset, c.alloc, c.data, .{ .allocate = .alloc_always });
            std.mem.doNotOptimizeAway(&p.value);
            p.deinit();
        }
    }.f);
    try printStats(out, "std.json.parseFromSlice (copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // zjson.parse (zero-copy)
    counter.reset();
    (try json.parseWith(Dataset, ca, payload, .{ .allocation = .borrow_strings })).deinit();
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const p = try json.parseWith(Dataset, c.alloc, c.data, .{ .allocation = .borrow_strings });
            std.mem.doNotOptimizeAway(&p.value);
            p.deinit();
        }
    }.f);
    try printStats(out, "zjson.parse (zero-copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // std.json.parseFromSlice (borrow)
    counter.reset();
    (try std.json.parseFromSlice(Dataset, ca, payload, .{ .allocate = .alloc_if_needed })).deinit();
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const p = try std.json.parseFromSlice(Dataset, c.alloc, c.data, .{ .allocate = .alloc_if_needed });
            std.mem.doNotOptimizeAway(&p.value);
            p.deinit();
        }
    }.f);
    try printStats(out, "std.json.parseFromSlice (borrow)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // zjson.parseValue (copy)
    counter.reset();
    (try json.parseValueWith(ca, payload, .{ .allocation = .copy_strings })).deinit();
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const d = try json.parseValueWith(c.alloc, c.data, .{ .allocation = .copy_strings });
            std.mem.doNotOptimizeAway(&d.root);
            d.deinit();
        }
    }.f);
    try printStats(out, "zjson.parseValue (copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // std.json.parseFromSlice(Value, copy)
    counter.reset();
    (try std.json.parseFromSlice(std.json.Value, ca, payload, .{ .allocate = .alloc_always })).deinit();
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const p = try std.json.parseFromSlice(std.json.Value, c.alloc, c.data, .{ .allocate = .alloc_always });
            std.mem.doNotOptimizeAway(&p.value);
            p.deinit();
        }
    }.f);
    try printStats(out, "std.json.parseFromSlice(Value,copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // zjson.parseValue (zero-copy)
    counter.reset();
    (try json.parseValueWith(ca, payload, .{ .allocation = .borrow_strings })).deinit();
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const d = try json.parseValueWith(c.alloc, c.data, .{ .allocation = .borrow_strings });
            std.mem.doNotOptimizeAway(&d.root);
            d.deinit();
        }
    }.f);
    try printStats(out, "zjson.parseValue (zero-copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // std.json.parseFromSlice(Value, borrow)
    counter.reset();
    (try std.json.parseFromSlice(std.json.Value, ca, payload, .{ .allocate = .alloc_if_needed })).deinit();
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const p = try std.json.parseFromSlice(std.json.Value, c.alloc, c.data, .{ .allocate = .alloc_if_needed });
            std.mem.doNotOptimizeAway(&p.value);
            p.deinit();
        }
    }.f);
    try printStats(out, "std.json.parseFromSlice(Value,brw)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // zjson.stringify
    counter.reset();
    const s_warm = try json.stringify(ca, parsed_sample.value);
    ca.free(s_warm);
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const s = try json.stringify(c.alloc, c.sample);
            std.mem.doNotOptimizeAway(s.ptr);
            c.alloc.free(s);
        }
    }.f);
    try printStats(out, "zjson.stringify", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // std.json.Stringify.valueAlloc
    counter.reset();
    const s_warm2 = try std.json.Stringify.valueAlloc(ca, parsed_sample.value, .{});
    ca.free(s_warm2);
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const s = try std.json.Stringify.valueAlloc(c.alloc, c.sample, .{});
            std.mem.doNotOptimizeAway(s.ptr);
            c.alloc.free(s);
        }
    }.f);
    try printStats(out, "std.json.Stringify.valueAlloc", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // zjson.stringifyPretty
    counter.reset();
    const sp_warm = try json.stringifyPretty(ca, parsed_sample.value);
    ca.free(sp_warm);
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const s = try json.stringifyPretty(c.alloc, c.sample);
            std.mem.doNotOptimizeAway(s.ptr);
            c.alloc.free(s);
        }
    }.f);
    try printStats(out, "zjson.stringifyPretty", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // std.json.Stringify.valueAlloc (pretty)
    counter.reset();
    const sp_warm2 = try std.json.Stringify.valueAlloc(ca, parsed_sample.value, .{ .whitespace = .indent_2 });
    ca.free(sp_warm2);
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const s = try std.json.Stringify.valueAlloc(c.alloc, c.sample, .{ .whitespace = .indent_2 });
            std.mem.doNotOptimizeAway(s.ptr);
            c.alloc.free(s);
        }
    }.f);
    try printStats(out, "std.json.Stringify (pretty)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // zjson.isValid & validateAs
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            std.mem.doNotOptimizeAway(json.isValid(c.data));
        }
    }.f);
    try printStats(out, "zjson.isValid", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = 0, .total_bytes = 0, .peak_bytes = 0 });

    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            try json.validateAs(Dataset, c.data, .{});
        }
    }.f);
    try printStats(out, "zjson.validateAs(Dataset)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = 0, .total_bytes = 0, .peak_bytes = 0 });

    // std.json.validate
    counter.reset();
    _ = try std.json.validate(ca, payload);
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            std.mem.doNotOptimizeAway(try std.json.validate(c.alloc, c.data));
        }
    }.f);
    try printStats(out, "std.json.validate", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // zjson.extractScalar
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            std.mem.doNotOptimizeAway(try json.extractScalar(u32, c.data, "version"));
        }
    }.f);
    try printStats(out, "zjson.extractScalar(full)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = 0, .total_bytes = 0, .peak_bytes = 0 });

    // Early-exit extraction reads only the prefix until matched: report latency and ops/s, NOT full-doc MB/s.
    const early_iters = @max(iters, 100_000);
    m = try measureLoop(io, runs, early_iters, ctx, struct {
        fn f(c: Ctx) !void {
            std.mem.doNotOptimizeAway(try json.extractScalarWith(u32, c.data, "version", .{ .validate_full = false }));
        }
    }.f);
    try printLatencyStats(out, "zjson.extractScalar(early,prefix)*", m, 0, 0, 0);

    // zjson.minify
    counter.reset();
    const min_warm = try json.minify(ca, payload);
    ca.free(min_warm);
    m = try measureLoop(io, runs, iters, ctx, struct {
        fn f(c: Ctx) !void {
            const s = try json.minify(c.alloc, c.data);
            std.mem.doNotOptimizeAway(s.ptr);
            c.alloc.free(s);
        }
    }.f);
    try printStats(out, "zjson.minify", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (input_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });
}

fn runSpecialWorkloads(out: *std.Io.Writer, io: std.Io, backing: Allocator) !void {
    try printHeader(out, "Specialized Workloads (5 runs, median)");
    const Ctx = struct { alloc: Allocator, data: []const u8 };
    var counter = CountingAllocator.init(backing);
    const ca = counter.allocator();

    // 1. Large numbers array (~100 KB)
    const nums = try buildNumbersJson(backing, 18000);
    defer backing.free(nums);
    const nums_f: f64 = @floatFromInt(nums.len);
    const nctx: Ctx = .{ .alloc = backing, .data = nums };

    counter.reset();
    (try json.parseWith([]i32, ca, nums, .{ .allocation = .copy_strings })).deinit();
    var m = try measureLoop(io, 5, 50, nctx, struct {
        fn f(c: Ctx) !void {
            const p = try json.parseWith([]i32, c.alloc, c.data, .{ .allocation = .copy_strings });
            std.mem.doNotOptimizeAway(p.value.ptr);
            p.deinit();
        }
    }.f);
    try printStats(out, "numbers[18k] zjson.parse (copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (nums_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    counter.reset();
    (try std.json.parseFromSlice([]i32, ca, nums, .{ .allocate = .alloc_always })).deinit();
    m = try measureLoop(io, 5, 50, nctx, struct {
        fn f(c: Ctx) !void {
            const p = try std.json.parseFromSlice([]i32, c.alloc, c.data, .{ .allocate = .alloc_always });
            std.mem.doNotOptimizeAway(p.value.ptr);
            p.deinit();
        }
    }.f);
    try printStats(out, "numbers[18k] std.json.parse (copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (nums_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // 2. Unicode + escapes (both sides explicitly using copy semantics)
    const uni = try buildUnicodeEscapeJson(backing, 2000);
    defer backing.free(uni);
    const uni_f: f64 = @floatFromInt(uni.len);
    const uctx: Ctx = .{ .alloc = backing, .data = uni };

    counter.reset();
    (try json.parseWith([][]const u8, ca, uni, .{ .allocation = .copy_strings })).deinit();
    m = try measureLoop(io, 5, 50, uctx, struct {
        fn f(c: Ctx) !void {
            const p = try json.parseWith([][]const u8, c.alloc, c.data, .{ .allocation = .copy_strings });
            std.mem.doNotOptimizeAway(p.value.ptr);
            p.deinit();
        }
    }.f);
    try printStats(out, "unicode+esc[2k] zjson.parse (copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (uni_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    counter.reset();
    (try std.json.parseFromSlice([][]const u8, ca, uni, .{ .allocate = .alloc_always })).deinit();
    m = try measureLoop(io, 5, 50, uctx, struct {
        fn f(c: Ctx) !void {
            const p = try std.json.parseFromSlice([][]const u8, c.alloc, c.data, .{ .allocate = .alloc_always });
            std.mem.doNotOptimizeAway(p.value.ptr);
            p.deinit();
        }
    }.f);
    try printStats(out, "unicode+esc[2k] std.json (copy)", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (uni_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // 3. Deep nesting (depth 100)
    const deep = try buildDeepJson(backing, 100);
    defer backing.free(deep);
    const deep_f: f64 = @floatFromInt(deep.len);
    const dctx: Ctx = .{ .alloc = backing, .data = deep };
    m = try measureLoop(io, 5, 500, dctx, struct {
        fn f(c: Ctx) !void {
            std.mem.doNotOptimizeAway(json.isValid(c.data));
        }
    }.f);
    try printStats(out, "deep(100) zjson.isValid", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (deep_f / m[0]) * 1000.0, .allocs = 0, .total_bytes = 0, .peak_bytes = 0 });

    // 4. JSON Lines streaming (~1 MB)
    const ndjson = try buildNdjson(backing, 10_000);
    defer backing.free(ndjson);
    const nd_f: f64 = @floatFromInt(ndjson.len);
    const ndctx: Ctx = .{ .alloc = backing, .data = ndjson };
    counter.reset();
    {
        var r: std.Io.Reader = .fixed(ndjson);
        var it = try json.lines(UserRecord, ca, &r);
        defer it.deinit();
        while (try it.next()) |rec| std.mem.doNotOptimizeAway(&rec);
    }
    m = try measureLoop(io, 5, 5, ndctx, struct {
        fn f(c: Ctx) !void {
            var r: std.Io.Reader = .fixed(c.data);
            var it = try json.lines(UserRecord, c.alloc, &r);
            defer it.deinit();
            while (try it.next()) |rec| std.mem.doNotOptimizeAway(&rec);
        }
    }.f);
    try printStats(out, "ndjson[10k] zjson.lines", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (nd_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });

    // 5. Streaming ArrayIterator (~800 KB)
    const arr_payload = try buildDatasetJson(backing, 5000);
    defer backing.free(arr_payload);
    const users_start = std.mem.indexOf(u8, arr_payload, "\"users\":[").? + 8;
    const just_arr = arr_payload[users_start .. arr_payload.len - 1];
    const arr_f: f64 = @floatFromInt(just_arr.len);
    const actx: Ctx = .{ .alloc = backing, .data = just_arr };
    counter.reset();
    {
        var r: std.Io.Reader = .fixed(just_arr);
        var it = try json.iterate(UserRecord, ca, &r);
        defer it.deinit();
        while (try it.next()) |rec| std.mem.doNotOptimizeAway(&rec);
    }
    m = try measureLoop(io, 5, 5, actx, struct {
        fn f(c: Ctx) !void {
            var r: std.Io.Reader = .fixed(c.data);
            var it = try json.iterate(UserRecord, c.alloc, &r);
            defer it.deinit();
            while (try it.next()) |rec| std.mem.doNotOptimizeAway(&rec);
        }
    }.f);
    try printStats(out, "stream[5k] zjson.iterate", .{ .median_ns = m[0], .min_ns = m[1], .max_ns = m[2], .mb_s = (arr_f / m[0]) * 1000.0, .allocs = counter.alloc_count, .total_bytes = counter.bytes_allocated, .peak_bytes = counter.peak_bytes });
}

pub fn main(init: std.process.Init) !void {
    const backing = init.gpa;
    const io = init.io;

    var stdout_buf: [16384]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_fw.interface;

    try out.print("zjson vs std.json extended benchmark (Zig {s}, mode={s})\n", .{
        @import("builtin").zig_version_string,
        @tagName(@import("builtin").mode),
    });
    try out.writeAll("Note: Alloc / Total Alloc B / Peak Alloc B are measured separately via CountingAllocator\n");
    try out.writeAll("(peak simultaneously live bytes requested from the passed Allocator, NOT total process RAM/RSS).\n");
    try out.writeAll("(*) extractScalar(early,prefix) stops once the target key is parsed; reported as latency and ops/s.\n");

    try runDatasetSuite(out, io, backing, "~350 B (Small)", 2, 3000, 5);
    try runDatasetSuite(out, io, backing, "~1 KB", 6, 1000, 5);
    try runDatasetSuite(out, io, backing, "~10 KB", 65, 200, 5);
    try runDatasetSuite(out, io, backing, "~100 KB", 630, 30, 5);
    try runDatasetSuite(out, io, backing, "~1 MB", 6300, 5, 5);
    try runSpecialWorkloads(out, io, backing);

    try out.flush();
}
