const std = @import("std");
const json = @import("zjson");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_fw.interface;

    var old_doc = try json.parseValue(gpa, "{\"server\":{\"host\":\"127.0.0.1\",\"port\":8080},\"debug\":true,\"a/b\":1}");
    defer old_doc.deinit();
    const new_doc = try json.parseValue(gpa, "{\"server\":{\"host\":\"0.0.0.0\",\"port\":3000},\"a/b\":2}");
    defer new_doc.deinit();

    // 1. RFC 6901 JSON Pointer with escaped slash (~1).
    const ptr_val = try old_doc.getPointer("/a~1b");
    try out.print("Pointer /a~1b: {d}\n", .{ptr_val.integer});

    // 2. RFC 6902 diff + transactional patch.
    const changes = try json.diff(gpa, old_doc.root, new_doc.root);
    defer changes.deinit();
    const diff_str = try changes.stringifyPretty(gpa);
    defer gpa.free(diff_str);
    try out.print("Diff:\n{s}\n", .{diff_str});

    var pdiag: json.PatchDiagnostics = .{};
    try old_doc.patchWith(changes.root, &pdiag);
    const patched_str = try old_doc.stringify(gpa);
    defer gpa.free(patched_str);
    try out.print("After patch: {s}\n", .{patched_str});

    // 3. RFC 7396 JSON Merge Patch (null deletes keys).
    const merge_src = try json.parseValue(gpa, "{\"server\":{\"port\":9090},\"a/b\":null}");
    defer merge_src.deinit();
    try old_doc.mergePatch(merge_src.root);
    const merged_str = try old_doc.stringify(gpa);
    defer gpa.free(merged_str);
    try out.print("After mergePatch: {s}\n", .{merged_str});

    try out.flush();
}
