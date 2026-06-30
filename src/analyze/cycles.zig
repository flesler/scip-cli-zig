const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const graph = @import("graph.zig");

fn cycle_touches_scope(cycle_line: []const u8, scope: []const u8) bool {
    var iter = std.mem.splitSequence(u8, cycle_line, " <-> ");
    var any = false;
    while (iter.next()) |part| {
        any = true;
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len > 0 and paths.path_in_scope(trimmed, scope)) return true;
    }
    if (!any) {
        iter = std.mem.splitSequence(u8, cycle_line, " -> ");
        while (iter.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            if (trimmed.len > 0 and paths.path_in_scope(trimmed, scope)) return true;
        }
    }
    return false;
}

pub fn run(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    limit: usize,
    include_tests: bool,
    scope: ?[]const u8,
) ![]const []const u8 {
    const cap = limit * 5;
    const two_way_sql =
        \\WITH edges AS (
    ++ graph.FILE_EDGES_SQL ++
        \\)
        \\SELECT e1.from_file || ' <-> ' || e1.to_file
        \\FROM edges e1
        \\JOIN edges e2 ON e1.from_file = e2.to_file AND e1.to_file = e2.from_file
        \\WHERE e1.from_file < e1.to_file
        \\ORDER BY 1
        \\LIMIT ?
    ;

    var stmt = try db.prepare(two_way_sql);
    defer stmt.deinit();
    try stmt.bindInt64(1, @intCast(cap));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const row = stmt.columnText(0);
        if (common.cycle_path_noise(row, include_tests)) continue;
        if (scope) |s| {
            if (!cycle_touches_scope(row, s)) continue;
        }
        try lines.append(allocator, try allocator.dupe(u8, row));
    }

    const edges = try graph.fetch_file_edges(allocator, db);
    defer {
        for (edges) |e| {
            allocator.free(e.from_file);
            allocator.free(e.to_file);
        }
        allocator.free(edges);
    }

    const longer = try graph.find_longer_cycles(allocator, edges, 8, cap);
    defer {
        for (longer) |line| allocator.free(line);
        allocator.free(longer);
    }

    for (longer) |path| {
        if (common.cycle_path_noise(path, include_tests)) continue;
        if (scope) |s| {
            if (!cycle_touches_scope(path, s)) continue;
        }
        var duped = false;
        for (lines.items) |existing| {
            if (std.mem.eql(u8, existing, path)) {
                duped = true;
                break;
            }
        }
        if (!duped) {
            try lines.append(allocator, try allocator.dupe(u8, path));
        }
    }

    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    if (lines.items.len > limit) {
        for (lines.items[limit..]) |line| allocator.free(line);
        lines.shrinkRetainingCapacity(limit);
    }

    return try lines.toOwnedSlice(allocator);
}
