const std = @import("std");
const sql = @import("../sql.zig");
const common = @import("common.zig");

pub fn cycles(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, include_tests: bool) !common.SectionResult {
    const effective_limit = if (limit == 0) common.DEFAULT_LIMIT else limit;

    const two_way_sql =
        \\SELECT DISTINCT
        \\    CASE WHEN d1.relative_path < d2.relative_path THEN d1.relative_path ELSE d2.relative_path END AS file_a,
        \\    CASE WHEN d1.relative_path < d2.relative_path THEN d2.relative_path ELSE d1.relative_path END AS file_b
        \\FROM mentions m
        \\JOIN chunks c1 ON m.chunk_id = c1.id
        \\JOIN documents d1 ON c1.document_id = d1.id
        \\JOIN defn_enclosing_ranges der ON m.symbol_id = der.symbol_id
        \\JOIN documents d2 ON der.document_id = d2.id
        \\JOIN mentions m2 ON m2.symbol_id = der.symbol_id
        \\JOIN chunks c2 ON m2.chunk_id = c2.id
        \\JOIN documents d3 ON c2.document_id = d3.id
        \\JOIN defn_enclosing_ranges der2 ON m2.symbol_id = der2.symbol_id
        \\JOIN documents d4 ON der2.document_id = d4.id
        \\WHERE d1.id = d4.id AND d2.id = d3.id
        \\  AND d1.id != d2.id
        \\  AND m.role != 1 AND m2.role != 1
        \\  AND (SELECT symbol FROM global_symbols WHERE id = m.symbol_id) NOT LIKE '%()%'
    ;

    var stmt = try db.prepare(two_way_sql);
    defer stmt.deinit();

    var pairs: std.ArrayList([]const u8) = .empty;
    defer {
        for (pairs.items) |s| allocator.free(s);
        pairs.deinit(allocator);
    }

    while (try stmt.step()) {
        const file_a = stmt.columnText(0);
        const file_b = stmt.columnText(1);

        if (!include_tests and (common.is_test_path(file_a) or common.is_test_path(file_b))) {
            continue;
        }

        const pair_str = try std.fmt.allocPrint(allocator, "{s} <-> {s}", .{ file_a, file_b });
        try pairs.append(allocator, pair_str);
    }

    std.mem.sort([]const u8, pairs.items, {}, struct {
        fn lessThan(ctx: void, a: []const u8, b: []const u8) bool {
            _ = ctx;
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    // Dedupe
    var deduped: std.ArrayList([]const u8) = .empty;
    defer deduped.deinit(allocator);

    var prev: ?[]const u8 = null;
    for (pairs.items) |pair| {
        if (prev == null or !std.mem.eql(u8, prev.?, pair)) {
            try deduped.append(allocator, pair);
            prev = pair;
        }
    }

    // For now, just return 2-node pairs (longer cycles deferred)
    var all_lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (all_lines.items) |s| allocator.free(s);
        all_lines.deinit(allocator);
    }

    for (deduped.items) |pair| {
        const copy = try allocator.dupe(u8, pair);
        try all_lines.append(allocator, copy);
    }

    // Limit total
    if (all_lines.items.len > effective_limit) {
        for (all_lines.items[effective_limit..]) |s| allocator.free(s);
        all_lines.shrinkRetainingCapacity(effective_limit);
    }

    const preface = try std.fmt.allocPrint(allocator, "2-node pairs: {d}", .{deduped.items.len});

    return common.format_section("Cycles", all_lines.items, preface);
}
