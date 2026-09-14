const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const live = @import("live.zig");
const sections = @import("sections.zig");

const DeadFileRow = struct {
    path: []const u8,
    doc_id: i64,
};

const Ctx = struct {
    allocator: std.mem.Allocator,
    db: *sql.Db,
    sql_base: []const u8,
    scope_params: []const []const u8,
    include_tests: bool,
};

fn fetchPage(ctx: Ctx, page_size: usize, offset: usize, rows: *std.ArrayList(DeadFileRow)) !void {
    const sql_with_page = try std.fmt.allocPrint(ctx.allocator, "{s} LIMIT ? OFFSET ?", .{ctx.sql_base});
    defer ctx.allocator.free(sql_with_page);

    var stmt = try ctx.db.prepare(sql_with_page);
    defer stmt.deinit();

    var param_idx: c_int = 1;
    for (ctx.scope_params) |param| {
        try stmt.bindText(param_idx, param);
        param_idx += 1;
    }
    try stmt.bindInt64(param_idx, @intCast(page_size));
    try stmt.bindInt64(param_idx + 1, @intCast(offset));

    while (try stmt.step()) {
        try rows.append(ctx.allocator, .{
            .path = try ctx.allocator.dupe(u8, stmt.columnText(0)),
            .doc_id = stmt.columnInt64(1),
        });
    }
}

fn acceptRow(ctx: Ctx, row: DeadFileRow, allocator: std.mem.Allocator) !?[]const u8 {
    defer ctx.allocator.free(row.path);
    if (!ctx.include_tests and common.is_test_path(row.path)) return null;
    if (common.is_dynamic_loader_path(row.path)) return null;
    if (live.is_low_signal_dead_file(ctx.db, row.doc_id)) return null;
    return try allocator.dupe(u8, row.path);
}

pub fn run(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    limit: usize,
    include_tests: bool,
    scope: ?[]const u8,
) ![]const []const u8 {
    const scope_filter = try paths.path_filter_sql(allocator, db, scope, "d");
    defer allocator.free(scope_filter.clause);

    const sql_base = try std.fmt.allocPrint(allocator,
        \\SELECT d.relative_path, d.id
        \\FROM documents d
        \\WHERE NOT EXISTS (
        \\    SELECT 1
        \\    FROM defn_enclosing_ranges der
        \\    JOIN mentions m ON m.symbol_id = der.symbol_id AND m.role != 1
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    WHERE der.document_id = d.id AND c.document_id != d.id
        \\){s}
        \\ORDER BY d.relative_path
    , .{scope_filter.clause});
    defer allocator.free(sql_base);

    const ctx = Ctx{
        .allocator = allocator,
        .db = db,
        .sql_base = sql_base,
        .scope_params = scope_filter.params,
        .include_tests = include_tests,
    };
    const lines = try common.collectUntilLimit(allocator, limit, DeadFileRow, ctx, fetchPage, acceptRow);
    if (lines.len == 0) {
        for (lines) |line| allocator.free(line);
        allocator.free(lines);
        return sections.empty_lines(allocator);
    }
    return lines;
}
