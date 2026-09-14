const std = @import("std");
const sql = @import("../sql.zig");
const common = @import("common.zig");
const live = @import("live.zig");
const sections = @import("sections.zig");
const symbol_checks = @import("symbol.zig");

fn file_path(scope: ?[]const u8) ?[]const u8 {
    return scope;
}

fn dead_in_file(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, scope: ?[]const u8) ![]const []const u8 {
    const relative_path = file_path(scope) orelse return sections.empty_lines(allocator);

    const sql_str =
        \\SELECT gs.id, gs.symbol, der.start_line, der.end_line, def_d.id
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\JOIN documents def_d ON der.document_id = def_d.id
        \\WHERE def_d.relative_path = ?
        \\  AND NOT EXISTS (
        \\      SELECT 1
        \\      FROM mentions m
        \\      JOIN chunks c ON m.chunk_id = c.id
        \\      WHERE m.symbol_id = gs.id
        \\        AND m.role != 1
        \\        AND c.document_id != def_d.id
        \\  )
        \\ORDER BY der.start_line
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindText(1, relative_path);
    try stmt.bindInt64(2, @intCast(limit * 5));

    var live_idx = try live.LiveIndex.init(allocator, db);
    defer live_idx.deinit();

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const sym_id = stmt.columnInt64(0);
        const symbol = stmt.columnText(1);
        const start = stmt.columnInt64(2);
        const end = stmt.columnInt64(3);
        const def_doc_id = stmt.columnInt64(4);

        if (common.analyze_noise(relative_path, symbol, true)) continue;
        if (live.has_same_file_reference_usage(db, sym_id, def_doc_id)) continue;
        if (live_idx.dead_export_noise(symbol, def_doc_id)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  {d}:{d}", .{
            common.short_name(symbol),
            start + 1,
            end + 1,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return sections.none_if_empty(allocator, &lines);
}

fn unreferenced_in_file(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, scope: ?[]const u8) ![]const []const u8 {
    const relative_path = file_path(scope) orelse return sections.empty_lines(allocator);

    const sql_str =
        \\SELECT gs.symbol, der.start_line, der.end_line, def_d.id
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\JOIN documents def_d ON der.document_id = def_d.id
        \\WHERE def_d.relative_path = ?
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM mentions m
        \\      WHERE m.symbol_id = gs.id AND m.role = 0
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM mentions m
        \\      JOIN chunks c ON m.chunk_id = c.id
        \\      WHERE m.symbol_id = gs.id AND m.role != 1 AND c.document_id != def_d.id
        \\  )
        \\ORDER BY der.start_line
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindText(1, relative_path);
    try stmt.bindInt64(2, @intCast(limit * 5));

    var live_idx = try live.LiveIndex.init(allocator, db);
    defer live_idx.deinit();

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const symbol = stmt.columnText(0);
        const start = stmt.columnInt64(1);
        const end = stmt.columnInt64(2);
        const def_doc_id = stmt.columnInt64(3);

        if (common.analyze_noise(relative_path, symbol, true)) continue;
        if (live_idx.dead_export_noise(symbol, def_doc_id)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  {d}:{d}", .{
            common.short_name(symbol),
            start + 1,
            end + 1,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return sections.none_if_empty(allocator, &lines);
}

fn unused_imports(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, scope: ?[]const u8) ![]const []const u8 {
    const relative_path = file_path(scope) orelse return sections.empty_lines(allocator);

    const sql_str =
        \\SELECT gs.symbol
        \\FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents imp_d ON c.document_id = imp_d.id
        \\JOIN global_symbols gs ON m.symbol_id = gs.id
        \\WHERE imp_d.relative_path = ?
        \\  AND m.role = 2
        \\  AND NOT EXISTS (
        \\      SELECT 1
        \\      FROM mentions ref_m
        \\      JOIN chunks ref_c ON ref_m.chunk_id = ref_c.id
        \\      WHERE ref_m.symbol_id = gs.id
        \\        AND ref_m.role NOT IN (1, 2)
        \\        AND ref_c.document_id = imp_d.id
        \\  )
        \\ORDER BY gs.symbol
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindText(1, relative_path);
    try stmt.bindInt64(2, @intCast(limit));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const symbol = stmt.columnText(0);
        const line = try allocator.dupe(u8, common.short_name(symbol));
        try lines.append(allocator, line);
    }

    return sections.none_if_empty(allocator, &lines);
}

fn same_file_only_in_file(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, scope: ?[]const u8) ![]const []const u8 {
    const relative_path = file_path(scope) orelse return sections.empty_lines(allocator);

    const sql_str =
        \\SELECT gs.symbol, der.start_line, der.end_line, def_d.id
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\JOIN documents def_d ON der.document_id = def_d.id
        \\WHERE def_d.relative_path = ?
        \\  AND EXISTS (
        \\      SELECT 1 FROM mentions m
        \\      JOIN chunks c ON m.chunk_id = c.id
        \\      WHERE m.symbol_id = gs.id AND m.role = 0 AND c.document_id = def_d.id
        \\  )
        \\  AND NOT EXISTS (
        \\      SELECT 1 FROM mentions m
        \\      JOIN chunks c ON m.chunk_id = c.id
        \\      WHERE m.symbol_id = gs.id AND m.role = 0 AND c.document_id != def_d.id
        \\  )
        \\ORDER BY der.start_line
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindText(1, relative_path);
    try stmt.bindInt64(2, @intCast(limit * 5));

    var live_idx = try live.LiveIndex.init(allocator, db);
    defer live_idx.deinit();

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const symbol = stmt.columnText(0);
        const start = stmt.columnInt64(1);
        const end = stmt.columnInt64(2);
        const def_doc_id = stmt.columnInt64(3);

        if (common.analyze_noise(relative_path, symbol, true)) continue;
        if (live_idx.same_file_export_noise(symbol, def_doc_id)) continue;
        if (!try live.file_has_scip_importers(allocator, db, relative_path, &live_idx, def_doc_id)) continue;

        const line = try std.fmt.allocPrint(allocator, "{s}  {d}:{d}", .{
            common.short_name(symbol),
            start + 1,
            end + 1,
        });
        try lines.append(allocator, line);
        if (lines.items.len >= limit) break;
    }

    return sections.none_if_empty(allocator, &lines);
}

fn change_surface(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, scope: ?[]const u8) ![]const []const u8 {
    const relative_path = file_path(scope) orelse return sections.empty_lines(allocator);

    const sql_str =
        \\SELECT gs.symbol, der.start_line, der.end_line,
        \\       COUNT(DISTINCT CASE WHEN ref_d.id != def_d.id THEN ref_d.id END) AS consumers
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\JOIN documents def_d ON der.document_id = def_d.id
        \\LEFT JOIN mentions m ON m.symbol_id = gs.id AND m.role != 1
        \\LEFT JOIN chunks c ON m.chunk_id = c.id
        \\LEFT JOIN documents ref_d ON c.document_id = ref_d.id
        \\WHERE def_d.relative_path = ?
        \\GROUP BY gs.id
        \\ORDER BY consumers DESC, der.start_line
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindText(1, relative_path);
    try stmt.bindInt64(2, @intCast(limit));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const symbol = stmt.columnText(0);
        const start = stmt.columnInt64(1);
        const end = stmt.columnInt64(2);
        const consumers = stmt.columnInt64(3);
        const risk: []const u8 = if (consumers > 10) "high" else if (consumers > 0) "medium" else "low";
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}  {d}:{d}  consumers={d}  risk={s}", .{
            common.short_name(symbol),
            start + 1,
            end + 1,
            consumers,
            risk,
        }));
    }

    return sections.none_if_empty(allocator, &lines);
}

fn file_consumers(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, scope: ?[]const u8) ![]const []const u8 {
    const relative_path = file_path(scope) orelse return sections.empty_lines(allocator);

    const sql_str =
        \\SELECT ref_d.relative_path, COUNT(DISTINCT gs.id) AS symbol_hits
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\JOIN documents def_d ON der.document_id = def_d.id
        \\JOIN mentions m ON m.symbol_id = gs.id AND m.role != 1
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents ref_d ON c.document_id = ref_d.id
        \\WHERE def_d.relative_path = ? AND ref_d.id != def_d.id
        \\GROUP BY ref_d.id
        \\ORDER BY symbol_hits DESC, ref_d.relative_path
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindText(1, relative_path);
    try stmt.bindInt64(2, @intCast(limit));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const path = stmt.columnText(0);
        const hits = stmt.columnInt64(1);
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}  symbols={d}", .{ path, hits }));
    }

    return sections.none_if_empty(allocator, &lines);
}

fn coupling_for(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, scope: ?[]const u8) ![]const []const u8 {
    const relative_path = file_path(scope) orelse return sections.empty_lines(allocator);

    const sql_str =
        \\SELECT other_file, shared FROM (
        \\    SELECT ref_d.relative_path AS other_file,
        \\           COUNT(DISTINCT gs.id) AS shared
        \\    FROM mentions m
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    JOIN documents ref_d ON c.document_id = ref_d.id
        \\    JOIN global_symbols gs ON m.symbol_id = gs.id
    ++ common.SYM_DEF_JOIN ++
        \\    WHERE m.role != 1 AND def_d.relative_path = ? AND ref_d.relative_path != ?
        \\    GROUP BY ref_d.id
        \\    UNION ALL
        \\    SELECT def_d.relative_path AS other_file,
        \\           COUNT(DISTINCT gs.id) AS shared
        \\    FROM mentions m
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    JOIN documents ref_d ON c.document_id = ref_d.id
        \\    JOIN global_symbols gs ON m.symbol_id = gs.id
    ++ common.SYM_DEF_JOIN ++
        \\    WHERE m.role != 1 AND ref_d.relative_path = ? AND def_d.relative_path != ?
        \\    GROUP BY def_d.id
        \\)
        \\ORDER BY shared DESC, other_file
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindText(1, relative_path);
    try stmt.bindText(2, relative_path);
    try stmt.bindText(3, relative_path);
    try stmt.bindText(4, relative_path);
    try stmt.bindInt64(5, @intCast(limit));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const other = stmt.columnText(0);
        const shared = stmt.columnInt64(1);
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}  shared={d}", .{ other, shared }));
    }

    return sections.none_if_empty(allocator, &lines);
}

fn imports_summary(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, scope: ?[]const u8) ![]const []const u8 {
    const relative_path = file_path(scope) orelse return sections.empty_lines(allocator);

    const count_sql =
        \\SELECT COUNT(DISTINCT m.symbol_id)
        \\FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents d ON c.document_id = d.id
        \\WHERE d.relative_path = ? AND m.role = 2
    ;
    var count_stmt = try db.prepare(count_sql);
    defer count_stmt.deinit();
    try count_stmt.bindText(1, relative_path);
    var total: i64 = 0;
    if (try count_stmt.step()) total = count_stmt.columnInt64(0);

    const sql_str =
        \\SELECT gs.symbol, def_d.relative_path AS from_file
        \\FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents imp_d ON c.document_id = imp_d.id
        \\JOIN global_symbols gs ON m.symbol_id = gs.id
        \\LEFT JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\LEFT JOIN documents def_d ON der.document_id = def_d.id
        \\WHERE imp_d.relative_path = ? AND m.role = 2
        \\ORDER BY gs.symbol
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindText(1, relative_path);
    try stmt.bindInt64(2, @intCast(limit));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    try lines.append(allocator, try std.fmt.allocPrint(allocator, "total imports: {d}", .{total}));
    while (try stmt.step()) {
        const symbol = stmt.columnText(0);
        const from_file = stmt.columnText(1);
        const src: []const u8 = if (from_file.len > 0) from_file else "(external)";
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "  {s}  from {s}", .{ common.short_name(symbol), src }));
    }

    return try lines.toOwnedSlice(allocator);
}

fn top_symbol_pressure(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, scope: ?[]const u8) ![]const []const u8 {
    const relative_path = file_path(scope) orelse return sections.empty_lines(allocator);
    const cap = @min(@as(usize, 5), limit);

    const sql_str =
        \\SELECT gs.id,
        \\       COUNT(DISTINCT CASE WHEN ref_d.id != def_d.id THEN ref_d.id END) AS consumers
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\JOIN documents def_d ON der.document_id = def_d.id
        \\LEFT JOIN mentions m ON m.symbol_id = gs.id AND m.role != 1
        \\LEFT JOIN chunks c ON m.chunk_id = c.id
        \\LEFT JOIN documents ref_d ON c.document_id = ref_d.id
        \\WHERE def_d.relative_path = ?
        \\GROUP BY gs.id
        \\HAVING consumers > 0
        \\ORDER BY consumers DESC, der.start_line
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindText(1, relative_path);
    try stmt.bindInt64(2, @intCast(cap));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const sym_id = stmt.columnInt64(0);
        const consumers = stmt.columnInt64(1);
        const pressure_lines = try symbol_checks.symbol_pressure(allocator, db, sym_id);
        defer {
            for (pressure_lines) |line| allocator.free(line);
            allocator.free(pressure_lines);
        }
        if (pressure_lines.len == 0) continue;
        if (std.mem.startsWith(u8, pressure_lines[0], "(")) continue;
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "consumers={d}  {s}", .{ consumers, pressure_lines[0] }));
    }

    return sections.none_if_empty(allocator, &lines);
}

fn run_file_checks(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    relative_path: []const u8,
    limit: usize,
    priorities: ?[]const sections.Priority,
    budget: *sections.RowBudget,
    include_top_symbols: bool,
    check_keys: ?[]const []const u8,
) ![]sections.RenderedSection {
    const title = try std.fmt.allocPrint(allocator, "({s})", .{relative_path});
    defer allocator.free(title);

    const t_unref = try std.fmt.allocPrint(allocator, "Unreferenced in file {s}", .{title});
    defer allocator.free(t_unref);
    const t_dead = try std.fmt.allocPrint(allocator, "Dead exports in file {s}", .{title});
    defer allocator.free(t_dead);
    const t_imports = try std.fmt.allocPrint(allocator, "Unused imports {s}", .{title});
    defer allocator.free(t_imports);
    const t_same = try std.fmt.allocPrint(allocator, "Same-file only {s}", .{title});
    defer allocator.free(t_same);
    const t_change = try std.fmt.allocPrint(allocator, "Change surface {s}", .{title});
    defer allocator.free(t_change);
    const t_consumers = try std.fmt.allocPrint(allocator, "File consumers {s}", .{title});
    defer allocator.free(t_consumers);
    const t_coupling = try std.fmt.allocPrint(allocator, "Coupling partners {s}", .{title});
    defer allocator.free(t_coupling);
    const t_imports_sum = try std.fmt.allocPrint(allocator, "Imports summary {s}", .{title});
    defer allocator.free(t_imports_sum);
    const t_top = try std.fmt.allocPrint(allocator, "Top symbols (by external consumers) {s}", .{title});
    defer allocator.free(t_top);

    var checks: std.ArrayList(sections.Check) = .empty;
    defer checks.deinit(allocator);
    try checks.appendSlice(allocator, &.{
        .{
            .key = "unreferenced",
            .priority = .high,
            .title = t_unref,
            .run = unreferenced_in_file,
            .false_positive_preface = "No mentions in the index — may still be used in-file via handlers or dynamic registration.",
        },
        .{ .key = "dead_in_file", .priority = .high, .title = t_dead, .run = dead_in_file },
        .{ .key = "unused_imports", .priority = .high, .title = t_imports, .run = unused_imports },
        .{ .key = "same_file_only", .priority = .medium, .title = t_same, .run = same_file_only_in_file },
        .{ .key = "change_surface", .priority = .medium, .title = t_change, .run = change_surface },
        .{ .key = "file_consumers", .priority = .medium, .title = t_consumers, .run = file_consumers },
        .{ .key = "coupling", .priority = .low, .title = t_coupling, .run = coupling_for },
        .{ .key = "imports_summary", .priority = .low, .title = t_imports_sum, .run = imports_summary },
    });
    if (include_top_symbols) {
        try checks.append(allocator, .{ .key = "top_symbols", .priority = .low, .title = t_top, .run = top_symbol_pressure });
    }

    return try sections.run_checks(allocator, checks.items, db, limit, priorities, true, relative_path, budget, check_keys);
}

pub fn run_all(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    relative_path: []const u8,
    limit: usize,
    priorities: ?[]const sections.Priority,
    budget: *sections.RowBudget,
    check_keys: ?[]const []const u8,
) ![]sections.RenderedSection {
    return run_file_checks(allocator, db, relative_path, limit, priorities, budget, true, check_keys);
}

pub fn run_all_sections_only(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    relative_path: []const u8,
    limit: usize,
    priorities: ?[]const sections.Priority,
    budget: *sections.RowBudget,
    check_keys: ?[]const []const u8,
) ![]sections.RenderedSection {
    return run_file_checks(allocator, db, relative_path, limit, priorities, budget, false, check_keys);
}
