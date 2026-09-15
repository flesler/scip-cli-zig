const std = @import("std");
const testing = std.testing;
const c = @import("c");
const sql = @import("sql.zig");
const analyze_db = @import("test_support/analyze_db.zig");
const live = @import("analyze/live.zig");
const sections = @import("analyze/sections.zig");

fn wrapDb(handle: *c.sqlite3) *sql.Db {
    const db = testing.allocator.create(sql.Db) catch @panic("oom");
    db.* = .{ .handle = handle };
    return db;
}

test "is_low_signal_dead_file module only" {
    var b = try analyze_db.Builder.openMemory();
    const doc_id = b.addFile("src/ui/widget.ts")[0];
    _ = b.defineModule("src/ui/widget.ts");
    const handle = b.finish();
    const db = wrapDb(handle);
    try testing.expect(live.is_low_signal_dead_file(db, doc_id));
    testing.allocator.destroy(db);
    _ = c.sqlite3_close(handle);
}

test "live_for reuses bound index" {
    const handle = try analyze_db.miniCodebaseDb();
    const db = wrapDb(handle);
    try live.bind_live(testing.allocator, db);
    const first = try live.live_for(testing.allocator, db);
    const second = try live.live_for(testing.allocator, db);
    try testing.expect(first.index == second.index);
    first.deinit();
    second.deinit();
    live.force_reset_binding(testing.allocator);
    testing.allocator.destroy(db);
    _ = c.sqlite3_close(handle);
}

fn mockRows(allocator: std.mem.Allocator, _: *sql.Db, limit: usize, _: bool, _: ?[]const u8) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < limit) : (i += 1) {
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "row{d}", .{i}));
    }
    return try lines.toOwnedSlice(allocator);
}

test "run_checks per_check_limit adds truncation line" {
    const handle = try analyze_db.miniCodebaseDb();
    const db = wrapDb(handle);
    const checks = [_]sections.Check{
        .{ .key = "cycles", .priority = .high, .title = "Mock", .run = mockRows },
    };
    var budget = sections.RowBudget.init(20);
    const rendered = try sections.run_checks(testing.allocator, &checks, db, 20, null, false, null, &budget, null, 1);
    defer sections.free_sections(testing.allocator, rendered);
    try testing.expect(rendered[0].lines.len == 2);
    live.force_reset_binding(testing.allocator);
    testing.allocator.destroy(db);
    _ = c.sqlite3_close(handle);
}

fn mockEmpty(allocator: std.mem.Allocator, _: *sql.Db, _: usize, _: bool, _: ?[]const u8) ![]const []const u8 {
    return sections.empty_lines(allocator);
}

test "run_checks skips redundant unreferenced" {
    const handle = try analyze_db.miniCodebaseDb();
    const db = wrapDb(handle);
    const checks = [_]sections.Check{
        .{ .key = "unreferenced", .priority = .high, .title = "Unreferenced", .run = mockEmpty },
        .{ .key = "dead_exports", .priority = .high, .title = "Dead exports", .run = mockEmpty },
    };
    var budget = sections.RowBudget.init(500);
    const rendered = try sections.run_checks(testing.allocator, &checks, db, 500, null, false, null, &budget, null, null);
    defer sections.free_sections(testing.allocator, rendered);
    try testing.expect(rendered.len == 1);
    try testing.expect(std.mem.indexOf(u8, rendered[0].title, "Dead exports") != null);
    live.force_reset_binding(testing.allocator);
    testing.allocator.destroy(db);
    _ = c.sqlite3_close(handle);
}

test "check_row_cap" {
    try testing.expectEqual(@as(usize, 3), sections.check_row_cap(10, 3));
    try testing.expectEqual(@as(usize, 10), sections.check_row_cap(10, null));
    try testing.expectEqual(@as(usize, 2), sections.check_row_cap(2, 5));
}
