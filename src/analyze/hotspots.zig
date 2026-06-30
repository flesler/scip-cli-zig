const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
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

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const symbol = stmt.columnText(0);
        const path = stmt.columnText(1);
        const ref_count = stmt.columnInt64(2);
        const file_count = stmt.columnInt64(3);

        if (common.analyze_noise(path, symbol, include_tests)) continue;
        if (symbols.is_module_symbol(symbol)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  refs={d}  files={d}  ({s})", .{
            common.short_name(symbol),
            ref_count,
            file_count,
            path,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return try lines.toOwnedSlice(allocator);
}
