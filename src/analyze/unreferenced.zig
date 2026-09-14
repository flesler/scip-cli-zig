const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const live = @import("live.zig");
const dead_rows = @import("dead_rows.zig");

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
        \\SELECT gs.id, gs.symbol, def_d.relative_path,
        \\       sym_def.end_line - sym_def.start_line + 1 AS loc,
        \\       def_d.id
        \\FROM global_symbols gs
        \\{s}
        \\WHERE NOT EXISTS (
        \\    SELECT 1 FROM mentions m
        \\    WHERE m.symbol_id = gs.id AND m.role = 0
        \\)
        \\AND NOT EXISTS (
        \\    SELECT 1 FROM mentions m
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    WHERE m.symbol_id = gs.id AND m.role != 1 AND c.document_id != def_d.id
        \\){s}
        \\ORDER BY loc DESC, def_d.relative_path
    , .{ common.SYM_DEF_JOIN, scope_filter.clause });
    defer allocator.free(sql_base);

    var live_idx = try live.LiveIndex.init(allocator, db);
    defer live_idx.deinit();

    return try dead_rows.collect_dead_export_rows(
        allocator,
        db,
        sql_base,
        scope_filter.params,
        &live_idx,
        include_tests,
        limit,
    );
}
