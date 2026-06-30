const std = @import("std");
const sql = @import("../sql.zig");
const common = @import("common.zig");

pub fn stale_types(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, include_tests: bool) !common.SectionResult {
    const effective_limit = if (limit == 0) common.DEFAULT_LIMIT else limit;

    const sql_str =
        \\SELECT
        \\    d.relative_path,
        \\    gs.symbol,
        \\    gs.name,
        \\    COUNT(DISTINCT CASE WHEN m.role != 1 THEN c.document_id END) as consumer_files
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON der.symbol_id = gs.id
        \\JOIN documents d ON der.document_id = d.id
        \\LEFT JOIN mentions m ON m.symbol_id = gs.id
        \\LEFT JOIN chunks c ON m.chunk_id = c.id
        \\WHERE gs.symbol LIKE '%#%'
        \\  AND gs.symbol NOT LIKE '%()%'
        \\GROUP BY gs.id
        \\HAVING consumer_files = 0
        \\ORDER BY d.relative_path, gs.symbol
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

        if (!include_tests and common.analyze_noise(rel_path, symbol, include_tests)) {
            continue;
        }

        if (common.stale_type_noise(rel_path, symbol, @intCast(consumer_files))) {
            continue;
        }

        const short = common.short_name(symbol);
        const line = try std.fmt.allocPrint(
            allocator,
            "[{d} consumers] {s}: {s} ({s})",
            .{ consumer_files, rel_path, short, name },
        );
        try lines.append(allocator, line);
    }

    return common.format_section("Stale types", lines.items, null);
}
