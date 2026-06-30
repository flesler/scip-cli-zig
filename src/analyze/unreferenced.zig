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

    const sql_str = try std.fmt.allocPrint(allocator,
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

    var owned: std.ArrayList(dead_rows.DeadExportRow) = .empty;
    defer {
        for (owned.items) |row| {
            allocator.free(row.symbol);
            allocator.free(row.path);
        }
        owned.deinit(allocator);
    }

    while (try stmt.step()) {
        try owned.append(allocator, .{
            .symbol_id = stmt.columnInt64(0),
            .symbol = try allocator.dupe(u8, stmt.columnText(1)),
            .path = try allocator.dupe(u8, stmt.columnText(2)),
            .loc = stmt.columnInt64(3),
            .def_doc_id = stmt.columnInt64(4),
        });
    }

    return try dead_rows.format_dead_export_rows(allocator, db, &live_idx, include_tests, limit, owned.items);
}
