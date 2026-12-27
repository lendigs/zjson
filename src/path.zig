//! Zero-allocation JSON path parser supporting dot notation, array indices,
//! backslash escapes, and quoted bracket keys.
//!
//! Supported syntax:
//! - `""` — root value
//! - `server.host` — nested object keys
//! - `users[0].name` — array indexing combined with object keys
//! - `matrix[1][2]` — chained array indices
//! - `a\.b.c` — backslash-escaped special characters in bare keys (`\.`, `\[`, `\]`, `\\`)
//! - `["a.b"]`, `['users[0]']`, `[""]` — quoted bracket keys supporting arbitrary characters

const std = @import("std");
const Allocator = std.mem.Allocator;
const PathError = @import("diagnostics.zig").PathError;

/// A single resolved step along a JSON path.
pub const Segment = union(enum) {
    key: []const u8,
    index: usize,
};

/// Result of calling `PathIterator.next`.
pub const OwnedSegment = struct {
    segment: Segment,
    /// True if `segment.key` was heap-allocated (because an escaped key exceeded the stack buffer).
    allocated: bool = false,

    pub fn deinit(self: OwnedSegment, allocator: Allocator) void {
        if (self.allocated) {
            allocator.free(self.segment.key);
        }
    }
};

/// Iterates over segments of a JSON path expression.
/// For typical keys, writes unescaped content into `stack_buf` with zero heap allocations.
pub const PathIterator = struct {
    path: []const u8,
    pos: usize = 0,
    after_dot: bool = false,
    stack_buf: [256]u8 = undefined,

    pub fn init(path: []const u8) PathIterator {
        return .{ .path = path };
    }

    /// Non-allocating variant of `next` for read-only traversal (returns `error.InvalidPath`
    /// if an escaped key exceeds `self.stack_buf`).
    pub fn nextNoAlloc(self: *PathIterator) PathError!?Segment {
        return self.nextNoAllocInto(&self.stack_buf);
    }

    /// Non-allocating variant writing unescaped keys into caller-provided `scratch`
    /// so multiple decoded segments can stay alive simultaneously without aliasing.
    pub fn nextNoAllocInto(self: *PathIterator, scratch: []u8) PathError!?Segment {
        const res = self.nextInto(scratch, null) catch |err| switch (err) {
            error.OutOfMemory => unreachable,
            else => |e| return e,
        };
        return if (res) |owned| owned.segment else null;
    }

    /// Returns the next segment, or `null` when the path is exhausted.
    /// The returned slice for `.key` borrows either `self.path`, `self.stack_buf`, or `allocator`
    /// (when `allocated == true`), so consume it before the next call to `next()`.
    pub fn next(self: *PathIterator, allocator: ?Allocator) (PathError || Allocator.Error)!?OwnedSegment {
        return self.nextInto(&self.stack_buf, allocator);
    }

    /// Returns the next segment, decoding escaped keys into caller-provided `scratch` first
    /// and falling back to `allocator` only when the unescaped key exceeds `scratch.len`.
    pub fn nextInto(self: *PathIterator, scratch: []u8, allocator: ?Allocator) (PathError || Allocator.Error)!?OwnedSegment {
        const p = self.path;
        if (self.pos >= p.len) {
            if (self.after_dot) return error.InvalidPath;
            return null;
        }

        if (self.pos > 0 and !self.after_dot) {
            if (p[self.pos] == '.') {
                self.pos += 1;
                self.after_dot = true;
                if (self.pos >= p.len) return error.InvalidPath;
            } else if (p[self.pos] != '[') {
                return error.InvalidPath;
            }
        }

        if (p[self.pos] == '.') {
            // Leading dot like ".foo" or double dot "a..b" is invalid.
            return error.InvalidPath;
        }

        if (p[self.pos] == '[') {
            self.after_dot = false;
            return try self.parseBracket(scratch, allocator);
        }

        self.after_dot = false;
        return try self.parseBareKey(scratch, allocator);
    }

    fn parseBracket(self: *PathIterator, scratch: []u8, allocator: ?Allocator) (PathError || Allocator.Error)!OwnedSegment {
        const p = self.path;
        self.pos += 1; // skip '['
        if (self.pos >= p.len) return error.InvalidPath;

        const first = p[self.pos];
        if (first == '"' or first == '\'') {
            return try self.parseQuotedKey(first, scratch, allocator);
        }

        // Array index: one or more ASCII digits followed by ']'.
        const start = self.pos;
        while (self.pos < p.len and p[self.pos] >= '0' and p[self.pos] <= '9') : (self.pos += 1) {}
        if (self.pos == start or self.pos >= p.len or p[self.pos] != ']') {
            return error.InvalidPath;
        }
        const digits = p[start..self.pos];
        self.pos += 1; // skip ']'
        const idx = std.fmt.parseInt(usize, digits, 10) catch return error.InvalidPath;
        return .{ .segment = .{ .index = idx } };
    }

    fn parseQuotedKey(self: *PathIterator, quote: u8, scratch: []u8, allocator: ?Allocator) (PathError || Allocator.Error)!OwnedSegment {
        const p = self.path;
        self.pos += 1; // skip opening quote
        const start = self.pos;
        var has_escape = false;
        var scan = start;

        while (scan < p.len) {
            const c = p[scan];
            if (c == quote) break;
            if (c == '\\') {
                has_escape = true;
                scan += 1;
                if (scan >= p.len) return error.InvalidPath;
            }
            scan += 1;
        }
        if (scan >= p.len or p[scan] != quote) return error.InvalidPath;
        if (scan + 1 >= p.len or p[scan + 1] != ']') return error.InvalidPath;

        if (!has_escape) {
            const key = p[start..scan];
            self.pos = scan + 2; // skip quote + ']'
            return .{ .segment = .{ .key = key } };
        }

        // Unescape into scratch first, falling back to allocator for long keys.
        var out_len: usize = 0;
        var i = start;
        var overflow = false;
        while (i < scan) : (i += 1) {
            var ch = p[i];
            if (ch == '\\') {
                i += 1;
                if (i >= scan) return error.InvalidPath;
                ch = switch (p[i]) {
                    '\\' => '\\',
                    '"' => '"',
                    '\'' => '\'',
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    else => return error.InvalidPath,
                };
            }
            if (out_len < scratch.len) {
                scratch[out_len] = ch;
                out_len += 1;
            } else {
                overflow = true;
                break;
            }
        }
        if (!overflow) {
            self.pos = scan + 2;
            return .{ .segment = .{ .key = scratch[0..out_len] } };
        }

        const gpa = allocator orelse return error.InvalidPath;
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(gpa);
        i = start;
        while (i < scan) : (i += 1) {
            var ch = p[i];
            if (ch == '\\') {
                i += 1;
                if (i >= scan) return error.InvalidPath;
                ch = switch (p[i]) {
                    '\\' => '\\',
                    '"' => '"',
                    '\'' => '\'',
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    else => return error.InvalidPath,
                };
            }
            try list.append(gpa, ch);
        }
        self.pos = scan + 2;
        return .{ .segment = .{ .key = try list.toOwnedSlice(gpa) }, .allocated = true };
    }

    fn parseBareKey(self: *PathIterator, scratch: []u8, allocator: ?Allocator) (PathError || Allocator.Error)!OwnedSegment {
        const p = self.path;
        const start = self.pos;
        var scan = start;
        var has_escape = false;

        while (scan < p.len) {
            const c = p[scan];
            if (c == '.' or c == '[') break;
            if (c == ']') return error.InvalidPath;
            if (c == '\\') {
                has_escape = true;
                scan += 1;
                if (scan >= p.len) return error.InvalidPath;
                switch (p[scan]) {
                    '.', '[', ']', '\\' => {},
                    else => return error.InvalidPath,
                }
            }
            scan += 1;
        }
        if (scan == start) return error.InvalidPath;

        if (!has_escape) {
            const key = p[start..scan];
            self.pos = scan;
            return .{ .segment = .{ .key = key } };
        }

        var out_len: usize = 0;
        var i = start;
        var overflow = false;
        while (i < scan) : (i += 1) {
            var ch = p[i];
            if (ch == '\\') {
                i += 1;
                ch = p[i];
            }
            if (out_len < scratch.len) {
                scratch[out_len] = ch;
                out_len += 1;
            } else {
                overflow = true;
                break;
            }
        }
        if (!overflow) {
            self.pos = scan;
            return .{ .segment = .{ .key = scratch[0..out_len] } };
        }

        const gpa = allocator orelse return error.InvalidPath;
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(gpa);
        i = start;
        while (i < scan) : (i += 1) {
            var ch = p[i];
            if (ch == '\\') {
                i += 1;
                ch = p[i];
            }
            try list.append(gpa, ch);
        }
        self.pos = scan;
        return .{ .segment = .{ .key = try list.toOwnedSlice(gpa) }, .allocated = true };
    }
};

test "path iterator basic and escaped keys" {
    var it = PathIterator.init("users[0].profile[\"a.b\"]['x[1]'].c\\.d");
    {
        const s = (try it.next(null)).?;
        try std.testing.expectEqualStrings("users", s.segment.key);
    }
    {
        const s = (try it.next(null)).?;
        try std.testing.expectEqual(@as(usize, 0), s.segment.index);
    }
    {
        const s = (try it.next(null)).?;
        try std.testing.expectEqualStrings("profile", s.segment.key);
    }
    {
        const s = (try it.next(null)).?;
        try std.testing.expectEqualStrings("a.b", s.segment.key);
    }
    {
        const s = (try it.next(null)).?;
        try std.testing.expectEqualStrings("x[1]", s.segment.key);
    }
    {
        const s = (try it.next(null)).?;
        try std.testing.expectEqualStrings("c.d", s.segment.key);
    }
    try std.testing.expect((try it.next(null)) == null);
    it = PathIterator.init("a\\.b[12][\"k\\\"v\"].end");
    try std.testing.expectEqualStrings("a.b", (try it.next(null)).?.segment.key);
    try std.testing.expectEqual(@as(usize, 12), (try it.next(null)).?.segment.index);
    try std.testing.expectEqualStrings("k\"v", (try it.next(null)).?.segment.key);
    try std.testing.expectEqualStrings("end", (try it.next(null)).?.segment.key);
    try std.testing.expect((try it.next(null)) == null);

    // Invalid paths
    const bad_paths = [_][]const u8{
        ".a",
        "a.",
        "a..b",
        "users[]",
        "users[abc]",
        "users[0",
        "a]",
        "[\"unclosed\"]x",
        "[\"unclosed",
        "a\\",
        "a\\n",
    };
    for (bad_paths) |bp| {
        var bad_it = PathIterator.init(bp);
        var failed = false;
        while (bad_it.next(null)) |maybe_seg| {
            if (maybe_seg == null) break;
        } else |_| {
            failed = true;
        }
        try std.testing.expect(failed);
    }
}
