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

fn accept_cycle_line(line: []const u8, include_tests: bool, scope: ?[]const u8) bool {
    if (common.cycle_path_noise(line, include_tests)) return false;
    if (scope) |s| {
        if (!cycle_touches_scope(line, s)) return false;
    }
    return true;
}

const TwoWayCtx = struct {
    allocator: std.mem.Allocator,
    db: *sql.Db,
    include_tests: bool,
    scope: ?[]const u8,
};

fn fetchTwoWayPage(ctx: TwoWayCtx, page_size: usize, offset: usize, rows: *std.ArrayList([]const u8)) !void {
    const two_way_sql =
        \\WITH edges AS (
    ++ graph.FILE_EDGES_SQL ++
        \\)
        \\SELECT e1.from_file || ' <-> ' || e1.to_file
        \\FROM edges e1
        \\JOIN edges e2 ON e1.from_file = e2.to_file AND e1.to_file = e2.from_file
        \\WHERE e1.from_file < e1.to_file
        \\ORDER BY 1
        \\LIMIT ? OFFSET ?
    ;

    var stmt = try ctx.db.prepare(two_way_sql);
    defer stmt.deinit();
    try stmt.bindInt64(1, @intCast(page_size));
    try stmt.bindInt64(2, @intCast(offset));

    while (try stmt.step()) {
        try rows.append(ctx.allocator, try ctx.allocator.dupe(u8, stmt.columnText(0)));
    }
}

fn acceptTwoWayRow(ctx: TwoWayCtx, row: []const u8, allocator: std.mem.Allocator) !?[]const u8 {
    defer ctx.allocator.free(row);
    if (!accept_cycle_line(row, ctx.include_tests, ctx.scope)) return null;
    return try allocator.dupe(u8, row);
}

const ProducerCtx = struct {
    allocator: std.mem.Allocator,
    db: *sql.Db,
    edges: []const graph.FileEdge,
    include_tests: bool,
    scope: ?[]const u8,
};

fn produceLongerCycles(ctx: ProducerCtx, cap: usize) ![]const []const u8 {
    return graph.find_longer_cycles(ctx.allocator, ctx.edges, 8, cap);
}

fn acceptLongerCycle(ctx: ProducerCtx, candidate: []const u8, allocator: std.mem.Allocator) !?[]const u8 {
    if (!accept_cycle_line(candidate, ctx.include_tests, ctx.scope)) return null;
    return try allocator.dupe(u8, candidate);
}

pub fn run(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    limit: usize,
    include_tests: bool,
    scope: ?[]const u8,
) ![]const []const u8 {
    const two_way_ctx = TwoWayCtx{
        .allocator = allocator,
        .db = db,
        .include_tests = include_tests,
        .scope = scope,
    };
    const lines = try common.collectUntilLimit(allocator, limit, []const u8, two_way_ctx, fetchTwoWayPage, acceptTwoWayRow);
    errdefer {
        for (lines) |line| allocator.free(line);
        allocator.free(lines);
    }
    if (lines.len >= limit) return lines;

    const edges = try graph.fetch_file_edges(allocator, db);
    defer {
        for (edges) |e| {
            allocator.free(e.from_file);
            allocator.free(e.to_file);
        }
        allocator.free(edges);
    }

    const producer_ctx = ProducerCtx{
        .allocator = allocator,
        .db = db,
        .edges = edges,
        .include_tests = include_tests,
        .scope = scope,
    };
    const longer = try common.collectFromProducer(
        allocator,
        limit - lines.len,
        producer_ctx,
        produceLongerCycles,
        acceptLongerCycle,
    );
    errdefer {
        for (longer) |line| allocator.free(line);
        allocator.free(longer);
    }

    var combined: std.ArrayList([]const u8) = .empty;
    try combined.appendSlice(allocator, lines);
    allocator.free(lines);
    try combined.appendSlice(allocator, longer);
    allocator.free(longer);
    return try combined.toOwnedSlice(allocator);
}
