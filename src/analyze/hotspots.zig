const std = @import("std");
const sql = @import("../sql.zig");
const common = @import("common.zig");

pub fn hotspots(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, include_tests: bool) !common.SectionResult {
    const effective_limit = if (limit == 0) common.DEFAULT_LIMIT else limit;

    const sql_str =
        \\SELECT
        \\    d.relative_path,
        \\    COUNT(DISTINCT gs.id) as symbols_defined,
        \\    COUNT(DISTINCT CASE WHEN m.role != 1 THEN m.symbol_id END) as symbols_used,
        \\    COUNT(DISTINCT CASE WHEN m.role != 1 AND c.document_id != d.id THEN c.document_id END) as external_consumers,
        \\    SUM(CASE WHEN m.role = 0 THEN 1 ELSE 0 END) as def_count,
        \\    SUM(CASE WHEN m.role != 0 THEN 1 ELSE 0 END) as ref_count
        \\FROM documents d
        \\LEFT JOIN chunks c ON c.document_id = d.id
        \\LEFT JOIN mentions m ON m.chunk_id = c.id
        \\LEFT JOIN global_symbols gs ON gs.id = m.symbol_id
        \\LEFT JOIN defn_enclosing_ranges der ON der.symbol_id = gs.id AND der.document_id = d.id
        \\GROUP BY d.id
        \\HAVING symbols_defined > 0 OR symbols_used > 0
        \\ORDER BY (symbols_defined * symbols_used) DESC, external_consumers DESC
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();

    try stmt.bindInt64(1, @intCast(effective_limit));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |s| allocator.free(s);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const rel_path = stmt.columnText(0);
        const symbols_defined = stmt.columnInt64(1);
        const symbols_used = stmt.columnInt64(2);
        const external_consumers = stmt.columnInt64(3);

        if (!include_tests and common.is_test_path(rel_path)) {
            continue;
        }

        const line = try std.fmt.allocPrint(
            allocator,
            "[{d} def, {d} use, {d} ext] {s}",
            .{ symbols_defined, symbols_used, external_consumers, rel_path },
        );
        try lines.append(allocator, line);
    }

    return common.format_section("Hotspots", lines.items, null);
}
