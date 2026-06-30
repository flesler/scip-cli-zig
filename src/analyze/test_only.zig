const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");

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

    const sql_str = try std.fmt.allocPrint(allocator,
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
    try stmt.bindInt64(param_idx, @intCast(limit * 10));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const symbol = stmt.columnText(0);
        const path = stmt.columnText(1);
        const consumer_paths = stmt.columnText(2);

        if (common.analyze_noise(path, symbol, include_tests)) continue;

        var all_test = true;
        var count: usize = 0;
        var parts = std.mem.tokenizeAny(u8, consumer_paths, ",");
        while (parts.next()) |part| {
            const trimmed = std.mem.trim(u8, part, " \t");
            if (trimmed.len == 0) continue;
            count += 1;
            if (!common.is_test_path(trimmed)) {
                all_test = false;
            }
        }
        if (count == 0 or !all_test) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  test_consumers={d}  ({s})", .{
            common.short_name(symbol),
            count,
            path,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return try lines.toOwnedSlice(allocator);
}
