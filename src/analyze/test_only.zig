const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");

const Row = struct {
    symbol: []const u8,
    path: []const u8,
    consumer_paths: []const u8,
};

const Ctx = struct {
    allocator: std.mem.Allocator,
    db: *sql.Db,
    sql_base: []const u8,
    scope_params: []const []const u8,
    include_tests: bool,
};

fn fetchPage(ctx: Ctx, page_size: usize, offset: usize, rows: *std.ArrayList(Row)) !void {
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
            .symbol = try ctx.allocator.dupe(u8, stmt.columnText(0)),
            .path = try ctx.allocator.dupe(u8, stmt.columnText(1)),
            .consumer_paths = try ctx.allocator.dupe(u8, stmt.columnText(2)),
        });
    }
}

fn acceptRow(ctx: Ctx, row: Row, allocator: std.mem.Allocator) !?[]const u8 {
    defer {
        ctx.allocator.free(row.symbol);
        ctx.allocator.free(row.path);
        ctx.allocator.free(row.consumer_paths);
    }
    if (common.analyze_noise(row.path, row.symbol, ctx.include_tests)) return null;

    var all_test = true;
    var count: usize = 0;
    var parts = std.mem.tokenizeAny(u8, row.consumer_paths, ",");
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) continue;
        count += 1;
        if (!common.is_test_path(trimmed)) {
            all_test = false;
        }
    }
    if (count == 0 or !all_test) return null;

    return try std.fmt.allocPrint(allocator, "{s}  test_consumers={d}  ({s})", .{
        common.short_name(row.symbol),
        count,
        row.path,
    });
}

pub fn run(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    limit: usize,
    include_tests: bool,
    scope: ?[]const u8,
) ![]const []const u8 {
    if (include_tests) return &.{};

    const scope_filter = try paths.path_filter_sql(allocator, db, scope, "def_d");
    defer allocator.free(scope_filter.clause);

    const sql_base = try std.fmt.allocPrint(allocator,
        \\SELECT gs.symbol, def_d.relative_path,
        \\       GROUP_CONCAT(DISTINCT ref_d.relative_path) AS consumer_paths
        \\FROM global_symbols gs
        \\{s}
        \\JOIN mentions m ON m.symbol_id = gs.id AND m.role != 1
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents ref_d ON c.document_id = ref_d.id
        \\WHERE ref_d.id != def_d.id{s}
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM mentions m2
        \\      JOIN chunks c2 ON m2.chunk_id = c2.id
        \\      WHERE m2.symbol_id = gs.id AND m2.role = 0 AND c2.document_id = def_d.id
        \\  )
        \\GROUP BY gs.id
        \\HAVING COUNT(DISTINCT ref_d.id) > 0
        \\ORDER BY def_d.relative_path, gs.symbol
    , .{ common.SYM_DEF_JOIN, scope_filter.clause });
    defer allocator.free(sql_base);

    const ctx = Ctx{
        .allocator = allocator,
        .db = db,
        .sql_base = sql_base,
        .scope_params = scope_filter.params,
        .include_tests = include_tests,
    };
    return common.collectUntilLimit(allocator, limit, Row, ctx, fetchPage, acceptRow);
}
