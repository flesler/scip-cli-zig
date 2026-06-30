const std = @import("std");
const sql = @import("../sql.zig");
const common = @import("common.zig");

pub fn dead_exports(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, include_tests: bool) !common.SectionResult {
    const effective_limit = if (limit == 0) common.DEFAULT_LIMIT else limit;

    const sql_str =
        \\SELECT
        \\    d.relative_path,
        \\    gs.symbol,
        \\    gs.name,
        \\    COUNT(DISTINCT CASE WHEN m.role != 1 THEN c.document_id END) as consumer_files,
        \\    COUNT(DISTINCT CASE WHEN m.role != 1 AND c.document_id != d.id THEN c.document_id END) as external_files,
        \\    SUM(CASE WHEN m.role = 0 THEN 1 ELSE 0 END) as def_count,
        \\    SUM(CASE WHEN m.role != 0 THEN 1 ELSE 0 END) as ref_count
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON der.symbol_id = gs.id
        \\JOIN documents d ON der.document_id = d.id
        \\LEFT JOIN mentions m ON m.symbol_id = gs.id
        \\LEFT JOIN chunks c ON m.chunk_id = c.id
        \\WHERE gs.symbol NOT LIKE '%()%'
        \\  AND gs.symbol NOT LIKE '%(%)%'
        \\  AND gs.symbol NOT LIKE '%/type/%'
        \\  AND gs.symbol NOT LIKE '%/module/%'
        \\GROUP BY gs.id
        \\HAVING def_count > 0 AND ref_count = 0 AND external_files = 0
        \\ORDER BY consumer_files DESC, d.relative_path, gs.symbol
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
        const symbol = stmt.columnText(1);
        const name = stmt.columnText(2);
        const consumer_files = stmt.columnInt64(3);
        const external_files = stmt.columnInt64(4);

        if (!include_tests and common.analyze_noise(rel_path, symbol, include_tests)) {
            continue;
        }

        const short = common.short_name(symbol);
        const line = try std.fmt.allocPrint(
            allocator,
            "[{d} files, {d} ext] {s}: {s} ({s})",
            .{ consumer_files, external_files, rel_path, short, name },
        );
        try lines.append(allocator, line);
    }

    return common.format_section("Dead exports", lines.items, null);
}
