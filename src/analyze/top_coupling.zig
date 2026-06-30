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
    const scope_filter = try paths.path_filter_sql_any(allocator, db, scope, &.{ "def_d", "ref_d" });
    defer allocator.free(scope_filter.clause);

    const sql_str = try std.fmt.allocPrint(allocator,
        \\SELECT def_d.relative_path AS file1,
        \\       ref_d.relative_path AS file2,
        \\       COUNT(DISTINCT gs.id) AS shared
        \\FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents ref_d ON c.document_id = ref_d.id
        \\JOIN global_symbols gs ON m.symbol_id = gs.id
        \\{s}
        \\WHERE m.role != 1 AND def_d.id != ref_d.id{s}
        \\GROUP BY def_d.id, ref_d.id
        \\ORDER BY shared DESC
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
        const file1 = stmt.columnText(0);
        const file2 = stmt.columnText(1);
        const shared = stmt.columnInt64(2);

        if (common.file_pair_noise(file1, file2, include_tests)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  <->  {s}  shared={d}", .{ file1, file2, shared });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return try lines.toOwnedSlice(allocator);
}
