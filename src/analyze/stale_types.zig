const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const live = @import("live.zig");
const symbols = @import("../symbols.zig");

pub fn run(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    limit: usize,
    include_tests: bool,
    scope: ?[]const u8,
) ![]const []const u8 {
    const scope_filter = try paths.path_filter_sql(allocator, db, scope, "def_d");
    defer allocator.free(scope_filter.clause);

    const sql_str = try std.fmt.allocPrint(allocator,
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
        \\LIMIT ?
    , .{ common.SYM_DEF_JOIN, scope_filter.clause });
    defer allocator.free(sql_str);

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();

    var param_idx: c_int = 1;
    for (scope_filter.params) |param| {
        try stmt.bindText(param_idx, param);
        param_idx += 1;
    }
    try stmt.bindInt64(param_idx, @intCast(limit * 5));

    var live_idx = try live.LiveIndex.init(allocator, db);
    defer live_idx.deinit();

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const sym_id = stmt.columnInt64(0);
        const symbol = stmt.columnText(1);
        const path = stmt.columnText(2);
        const def_doc_id = stmt.columnInt64(3);
        const consumers: usize = @intCast(stmt.columnInt64(4));

        if (common.analyze_noise(path, symbol, include_tests)) continue;
        if (common.stale_type_noise(path, symbol, consumers)) continue;
        if (live.has_same_file_reference_usage(db, sym_id, def_doc_id)) continue;
        if (live_idx.stale_type_live_noise(symbol, def_doc_id)) continue;
        if (symbols.is_module_symbol(symbol)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  consumers={d}  ({s})", .{
            common.short_name(symbol),
            consumers,
            path,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return try lines.toOwnedSlice(allocator);
}
