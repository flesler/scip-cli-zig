const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const live = @import("live.zig");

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
        const symbol = stmt.columnText(0);
        const path = stmt.columnText(1);
        const loc = stmt.columnInt64(2);
        const def_doc_id = stmt.columnInt64(3);

        if (common.analyze_noise(path, symbol, include_tests)) continue;
        if (live_idx.same_file_export_noise(symbol, def_doc_id)) continue;
        if (!try live.file_has_scip_importers(allocator, db, path, &live_idx, def_doc_id)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  loc={d}  ({s})", .{
            common.short_name(symbol),
            loc,
            path,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return try lines.toOwnedSlice(allocator);
}
