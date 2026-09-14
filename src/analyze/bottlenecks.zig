const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const symbols = @import("../symbols.zig");

const Row = struct {
    symbol: []const u8,
    path: []const u8,
    fan_in: i64,
    fan_out: i64,
    loc: i64,
    score: i64,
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
            .fan_in = stmt.columnInt64(2),
            .fan_out = stmt.columnInt64(3),
            .loc = stmt.columnInt64(4),
            .score = stmt.columnInt64(5),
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
    return try std.fmt.allocPrint(allocator, "{s}  score={d}  loc={d}  fan_in={d}  fan_out={d}  ({s})", .{
        common.short_name(row.symbol),
        row.score,
        row.loc,
        row.fan_in,
        row.fan_out,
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
        \\WITH fan_in AS (
        \\    SELECT gs.id AS symbol_id,
        \\           COUNT(DISTINCT ref_d.id) AS fan_in
        \\    FROM global_symbols gs
        \\    {s}
        \\    JOIN mentions m ON m.symbol_id = gs.id AND m.role != 1
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    JOIN documents ref_d ON c.document_id = ref_d.id
        \\    WHERE ref_d.id != def_d.id
        \\    GROUP BY gs.id
        \\),
        \\fan_out AS (
        \\    SELECT der.symbol_id,
        \\           COUNT(DISTINCT m.symbol_id) AS fan_out
        \\    FROM defn_enclosing_ranges der
        \\    JOIN documents def_doc ON der.document_id = def_doc.id
        \\    JOIN chunks c ON c.document_id = def_doc.id
        \\    JOIN mentions m ON m.chunk_id = c.id AND m.role NOT IN (1, 2)
        \\    JOIN defn_enclosing_ranges callee_def ON m.symbol_id = callee_def.symbol_id
        \\    JOIN documents callee_doc ON callee_def.document_id = callee_doc.id
        \\    WHERE callee_doc.id != def_doc.id
        \\    GROUP BY der.symbol_id
        \\)
        \\SELECT gs.symbol, def_d.relative_path, fi.fan_in, fo.fan_out,
        \\       sym_def.end_line - sym_def.start_line + 1 AS loc,
        \\       fi.fan_in * fo.fan_out AS score
        \\FROM global_symbols gs
        \\{s}
        \\JOIN fan_in fi ON fi.symbol_id = gs.id
        \\JOIN fan_out fo ON fo.symbol_id = gs.id
        \\WHERE fi.fan_in >= 1 AND fo.fan_out >= 1{s}
        \\ORDER BY score DESC, fi.fan_in DESC
    , .{ common.SYM_DEF_JOIN, common.SYM_DEF_JOIN, scope_filter.clause });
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
