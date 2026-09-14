const std = @import("std");
const c = @import("c");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const sections = @import("sections.zig");

pub fn run(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    limit: usize,
    include_tests: bool,
    scope: ?[]const u8,
) ![]const []const u8 {
    const scope_filter = try paths.path_filter_sql(allocator, db, scope, "d");
    defer allocator.free(scope_filter.clause);

    const sql_str = try std.fmt.allocPrint(allocator,
        \\SELECT d.relative_path
        \\FROM documents d
        \\WHERE NOT EXISTS (
        \\    SELECT 1
        \\    FROM defn_enclosing_ranges der
        \\    JOIN mentions m ON m.symbol_id = der.symbol_id AND m.role != 1
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    WHERE der.document_id = d.id AND c.document_id != d.id
        \\){s}
        \\ORDER BY d.relative_path
        \\LIMIT ?
    , .{scope_filter.clause});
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
        const path = stmt.columnText(0);
        if (!include_tests and common.is_test_path(path)) continue;
        if (common.is_generated_analyze_path(path)) continue;
        try lines.append(allocator, try allocator.dupe(u8, path));
        if (lines.items.len >= limit) break;
    }

    return sections.none_if_empty(allocator, &lines);
}
