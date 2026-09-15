const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const live = @import("live.zig");
const symbols = @import("../symbols.zig");

const Row = struct {
    sym_id: i64,
    symbol: []const u8,
    path: []const u8,
    def_doc_id: i64,
    consumers: usize,
};

const Ctx = struct {
    allocator: std.mem.Allocator,
    db: *sql.Db,
    sql_base: []const u8,
    scope_params: []const []const u8,
    live_idx: *const live.LiveIndex,
    include_tests: bool,
};

fn fetchPage(ctx: *Ctx, page_size: usize, offset: usize, rows: *std.ArrayList(Row)) !void {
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
            .sym_id = stmt.columnInt64(0),
            .symbol = try ctx.allocator.dupe(u8, stmt.columnText(1)),
            .path = try ctx.allocator.dupe(u8, stmt.columnText(2)),
            .def_doc_id = stmt.columnInt64(3),
            .consumers = @intCast(stmt.columnInt64(4)),
        });
    }
}

fn acceptRow(ctx: *Ctx, row: Row, allocator: std.mem.Allocator) !?[]const u8 {
    defer {
        ctx.allocator.free(row.symbol);
        ctx.allocator.free(row.path);
    }
    if (common.analyze_noise(row.path, row.symbol, ctx.include_tests)) return null;
    if (common.stale_type_noise(row.path, row.symbol, row.consumers)) return null;
    if (live.has_same_file_reference_usage(ctx.db, row.sym_id, row.def_doc_id)) return null;
    if (ctx.live_idx.stale_type_live_noise(row.symbol, row.def_doc_id)) return null;
    if (symbols.is_module_symbol(row.symbol)) return null;
    return try std.fmt.allocPrint(allocator, "{s}  consumers={d}  ({s})", .{
        common.short_name(row.symbol),
        row.consumers,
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
        \\SELECT gs.id, gs.symbol, def_d.relative_path, def_d.id,
        \\       COUNT(DISTINCT CASE WHEN ref_d.id != def_d.id THEN ref_d.id END) AS consumers
        \\FROM global_symbols gs
        \\{s}
        \\LEFT JOIN mentions m ON m.symbol_id = gs.id AND m.role != 1
        \\LEFT JOIN chunks c ON m.chunk_id = c.id
        \\LEFT JOIN documents ref_d ON c.document_id = ref_d.id
        \\WHERE gs.symbol LIKE '%#'
        \\  AND gs.symbol NOT LIKE '%().'
        \\  AND gs.symbol NOT LIKE '%#typeLiteral%'{s}
        \\GROUP BY gs.id
        \\HAVING consumers = 0
        \\ORDER BY consumers ASC, def_d.relative_path
    , .{ common.SYM_DEF_JOIN, scope_filter.clause });
    defer allocator.free(sql_base);

    var live_ref = try live.live_for(allocator, db);
    defer live_ref.deinit();
    var ctx = Ctx{
        .allocator = allocator,
        .db = db,
        .sql_base = sql_base,
        .scope_params = scope_filter.params,
        .live_idx = live_ref.index,
        .include_tests = include_tests,
    };
    return common.collectUntilLimit(allocator, limit, Row, &ctx, fetchPage, acceptRow);
}
