const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const common = @import("common.zig");
const symbols = @import("../symbols.zig");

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
        \\WITH fan_in AS (
        \\    SELECT gs.id AS symbol_id,
        \\           COUNT(DISTINCT ref_d.id) AS fan_in
        \\    FROM global_symbols gs
        \\    {s}
        \\    JOIN mentions m ON m.symbol_id = gs.id AND m.role != 1
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    JOIN documents ref_d ON c.document_id = ref_d.id
        \\    WHERE ref_d.id != def_d.id
        \\    GROUP BY gs.id
        \\),
        \\fan_out AS (
        \\    SELECT der.symbol_id,
        \\           COUNT(DISTINCT m.symbol_id) AS fan_out
        \\    FROM defn_enclosing_ranges der
        \\    JOIN documents def_doc ON der.document_id = def_doc.id
        \\    JOIN chunks c ON c.document_id = def_doc.id
        \\    JOIN mentions m ON m.chunk_id = c.id AND m.role NOT IN (1, 2)
        \\    JOIN defn_enclosing_ranges callee_def ON m.symbol_id = callee_def.symbol_id
        \\    JOIN documents callee_doc ON callee_def.document_id = callee_doc.id
        \\    WHERE callee_doc.id != def_doc.id
        \\    GROUP BY der.symbol_id
        \\)
        \\SELECT gs.symbol, def_d.relative_path, fi.fan_in, fo.fan_out,
        \\       sym_def.end_line - sym_def.start_line + 1 AS loc,
        \\       fi.fan_in * fo.fan_out AS score
        \\FROM global_symbols gs
        \\{s}
        \\JOIN fan_in fi ON fi.symbol_id = gs.id
        \\JOIN fan_out fo ON fo.symbol_id = gs.id
        \\WHERE fi.fan_in >= 1 AND fo.fan_out >= 1{s}
        \\ORDER BY score DESC, fi.fan_in DESC
        \\LIMIT ?
    , .{ common.SYM_DEF_JOIN, common.SYM_DEF_JOIN, scope_filter.clause });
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
        const symbol = stmt.columnText(0);
        const path = stmt.columnText(1);
        const fan_in = stmt.columnInt64(2);
        const fan_out = stmt.columnInt64(3);
        const loc = stmt.columnInt64(4);
        const score = stmt.columnInt64(5);

        if (common.analyze_noise(path, symbol, include_tests)) continue;
        if (symbols.is_module_symbol(symbol)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  score={d}  loc={d}  fan_in={d}  fan_out={d}  ({s})", .{
            common.short_name(symbol),
            score,
            loc,
            fan_in,
            fan_out,
            path,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return try lines.toOwnedSlice(allocator);
}
