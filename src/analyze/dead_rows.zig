const std = @import("std");
const sql = @import("../sql.zig");
const common = @import("common.zig");
const live = @import("live.zig");
const symbols = @import("../symbols.zig");

pub const DeadExportRow = struct {
    symbol_id: i64,
    symbol: []const u8,
    path: []const u8,
    loc: i64,
    def_doc_id: i64,
};

const CollectCtx = struct {
    allocator: std.mem.Allocator,
    db: *sql.Db,
    sql_base: []const u8,
    scope_params: []const []const u8,
    live_idx: *const live.LiveIndex,
    include_tests: bool,
};

fn fetchDeadExportPage(ctx: CollectCtx, page_size: usize, offset: usize, rows: *std.ArrayList(DeadExportRow)) !void {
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
            .symbol_id = stmt.columnInt64(0),
            .symbol = try ctx.allocator.dupe(u8, stmt.columnText(1)),
            .path = try ctx.allocator.dupe(u8, stmt.columnText(2)),
            .loc = stmt.columnInt64(3),
            .def_doc_id = stmt.columnInt64(4),
        });
    }
}

fn acceptDeadExportRow(ctx: CollectCtx, row: DeadExportRow, allocator: std.mem.Allocator) !?[]const u8 {
    defer {
        ctx.allocator.free(row.symbol);
        ctx.allocator.free(row.path);
    }
    if (common.analyze_noise(row.path, row.symbol, ctx.include_tests)) return null;
    if (live.has_same_file_reference_usage(ctx.db, row.symbol_id, row.def_doc_id)) return null;
    if (live.has_same_file_usage_mention(ctx.db, row.symbol_id, row.def_doc_id)) return null;
    if (ctx.live_idx.dead_export_noise(row.symbol, row.def_doc_id)) return null;
    if (symbols.is_module_symbol(row.symbol)) return null;
    return try std.fmt.allocPrint(allocator, "{s}  loc={d}  ({s})", .{
        common.short_name(row.symbol),
        row.loc,
        row.path,
    });
}

pub fn collect_dead_export_rows(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    sql_base: []const u8,
    scope_params: []const []const u8,
    live_idx: *const live.LiveIndex,
    include_tests: bool,
    limit: usize,
) ![]const []const u8 {
    const ctx = CollectCtx{
        .allocator = allocator,
        .db = db,
        .sql_base = sql_base,
        .scope_params = scope_params,
        .live_idx = live_idx,
        .include_tests = include_tests,
    };
    return common.collectUntilLimit(allocator, limit, DeadExportRow, ctx, fetchDeadExportPage, acceptDeadExportRow);
}

pub fn format_dead_export_rows(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    live_idx: *const live.LiveIndex,
    include_tests: bool,
    limit: usize,
    rows: []const DeadExportRow,
) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    for (rows) |row| {
        if (common.analyze_noise(row.path, row.symbol, include_tests)) continue;
        if (live.has_same_file_reference_usage(db, row.symbol_id, row.def_doc_id)) continue;
        if (live.has_same_file_usage_mention(db, row.symbol_id, row.def_doc_id)) continue;
        if (live_idx.dead_export_noise(row.symbol, row.def_doc_id)) continue;
        if (symbols.is_module_symbol(row.symbol)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  loc={d}  ({s})", .{
            common.short_name(row.symbol),
            row.loc,
            row.path,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return try lines.toOwnedSlice(allocator);
}
