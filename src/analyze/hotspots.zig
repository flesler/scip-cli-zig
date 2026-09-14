const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const symbols = @import("../symbols.zig");

const Row = struct {
    symbol: []const u8,
    path: []const u8,
    ref_count: i64,
    file_count: i64,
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
            .ref_count = stmt.columnInt64(2),
            .file_count = stmt.columnInt64(3),
        });
    }
}

fn acceptRow(ctx: Ctx, row: Row, allocator: std.mem.Allocator) !?[]const u8 {
    defer {
        ctx.allocator.free(row.symbol);
        ctx.allocator.free(row.path);
    }
    if (common.analyze_noise(row.path, row.symbol, ctx.include_tests)) return null;
    if (symbols.is_module_symbol(row.symbol)) return null;
    return try std.fmt.allocPrint(allocator, "{s}  refs={d}  files={d}  ({s})", .{
        common.short_name(row.symbol),
        row.ref_count,
        row.file_count,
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
    const scope_filter = try paths.path_filter_sql(allocator, db, scope, "def_d");
    defer allocator.free(scope_filter.clause);

    const sql_base = try std.fmt.allocPrint(allocator,
        \\SELECT gs.symbol, def_d.relative_path,
        \\       COUNT(*) AS ref_count,
        \\       COUNT(DISTINCT ref_d.id) AS file_count
        \\FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents ref_d ON c.document_id = ref_d.id
        \\JOIN global_symbols gs ON m.symbol_id = gs.id
        \\{s}
        \\WHERE m.role != 1{s}
        \\GROUP BY gs.id
        \\ORDER BY ref_count DESC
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
