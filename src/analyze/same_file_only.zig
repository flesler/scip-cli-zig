const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const live = @import("live.zig");

const Row = struct {
    symbol: []const u8,
    path: []const u8,
    loc: i64,
    def_doc_id: i64,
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
            .symbol = try ctx.allocator.dupe(u8, stmt.columnText(0)),
            .path = try ctx.allocator.dupe(u8, stmt.columnText(1)),
            .loc = stmt.columnInt64(2),
            .def_doc_id = stmt.columnInt64(3),
        });
    }
}

fn acceptRow(ctx: *Ctx, row: Row, allocator: std.mem.Allocator) !?[]const u8 {
    defer {
        ctx.allocator.free(row.symbol);
        ctx.allocator.free(row.path);
    }
    if (common.analyze_noise(row.path, row.symbol, ctx.include_tests)) return null;
    if (ctx.live_idx.same_file_export_noise(row.symbol, row.def_doc_id)) return null;
    if (!try live.file_has_scip_importers(ctx.allocator, ctx.db, row.path, ctx.live_idx, row.def_doc_id)) return null;
    return try std.fmt.allocPrint(allocator, "{s}  loc={d}  ({s})", .{
        common.short_name(row.symbol),
        row.loc,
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
        \\       sym_def.end_line - sym_def.start_line + 1 AS loc,
        \\       def_d.id
        \\FROM global_symbols gs
        \\{s}
        \\WHERE EXISTS (
        \\    SELECT 1 FROM mentions m
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    WHERE m.symbol_id = gs.id AND m.role = 0 AND c.document_id = def_d.id
        \\)
        \\AND NOT EXISTS (
        \\    SELECT 1 FROM mentions m
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    WHERE m.symbol_id = gs.id AND m.role = 0 AND c.document_id != def_d.id
        \\){s}
        \\ORDER BY loc DESC, def_d.relative_path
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
