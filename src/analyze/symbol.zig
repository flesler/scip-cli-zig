const std = @import("std");
const sql = @import("../sql.zig");
const symbols = @import("../symbols.zig");
const common = @import("common.zig");
const sections = @import("sections.zig");

threadlocal var bind_symbol_id: i64 = 0;

pub fn symbol_pressure(allocator: std.mem.Allocator, db: *sql.Db, symbol_id: i64) ![]const []const u8 {
    const sql_str =
        \\WITH target AS (
        \\    SELECT gs.id, gs.symbol, der.document_id, der.start_line, der.end_line
        \\    FROM global_symbols gs
        \\    JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\    WHERE gs.id = ?
        \\),
        \\fan_in AS (
        \\    SELECT COUNT(DISTINCT ref_d.id) AS n
        \\    FROM mentions m
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    JOIN documents ref_d ON c.document_id = ref_d.id
        \\    JOIN target t ON m.symbol_id = t.id
        \\    WHERE m.role != 1 AND ref_d.id != t.document_id
        \\),
        \\fan_out AS (
        \\    SELECT COUNT(DISTINCT m.symbol_id) AS n
        \\    FROM target t
        \\    JOIN chunks c ON c.document_id = t.document_id
        \\    JOIN mentions m ON m.chunk_id = c.id AND m.role NOT IN (1, 2)
        \\    JOIN defn_enclosing_ranges callee ON m.symbol_id = callee.symbol_id
        \\    WHERE callee.document_id != t.document_id
        \\)
        \\SELECT t.symbol, t.end_line - t.start_line + 1, fan_in.n, fan_out.n
        \\FROM target t, fan_in, fan_out
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindInt64(1, symbol_id);

    if (!try stmt.step()) {
        const line = try allocator.dupe(u8, "(symbol not found)");
        const lines = try allocator.alloc([]const u8, 1);
        lines[0] = line;
        return lines;
    }

    const symbol = stmt.columnText(0);
    const loc = stmt.columnInt64(1);
    const fan_in = stmt.columnInt64(2);
    const fan_out = stmt.columnInt64(3);

    const line = try std.fmt.allocPrint(allocator, "{s}  loc={d}  fan_in={d}  fan_out={d}  pressure={d}", .{
        common.short_name(symbol),
        loc,
        fan_in,
        fan_out,
        fan_in * fan_out,
    });
    const lines = try allocator.alloc([]const u8, 1);
    lines[0] = line;
    return lines;
}

fn consumer_files(allocator: std.mem.Allocator, db: *sql.Db, symbol_id: i64, limit: usize) ![]const []const u8 {
    const sql_str =
        \\SELECT ref_d.relative_path, COUNT(*) AS ref_count
        \\FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents ref_d ON c.document_id = ref_d.id
        \\JOIN defn_enclosing_ranges der ON m.symbol_id = der.symbol_id
        \\JOIN documents def_d ON der.document_id = def_d.id
        \\WHERE m.symbol_id = ? AND m.role != 1 AND ref_d.id != def_d.id
        \\GROUP BY ref_d.id
        \\ORDER BY ref_count DESC, ref_d.relative_path
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindInt64(1, symbol_id);
    try stmt.bindInt64(2, @intCast(limit));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const path = stmt.columnText(0);
        const count = stmt.columnInt64(1);
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}  refs={d}", .{ path, count }));
    }
    return sections.none_if_empty(allocator, &lines);
}

fn dependencies(allocator: std.mem.Allocator, db: *sql.Db, symbol_id: i64, limit: usize) ![]const []const u8 {
    const sql_str =
        \\SELECT DISTINCT gs.symbol, callee_d.relative_path
        \\FROM global_symbols target_gs
        \\JOIN defn_enclosing_ranges target_der ON target_gs.id = target_der.symbol_id
        \\JOIN chunks c ON c.document_id = target_der.document_id
        \\JOIN mentions m ON m.chunk_id = c.id AND m.role NOT IN (1, 2)
        \\JOIN global_symbols gs ON m.symbol_id = gs.id
        \\JOIN defn_enclosing_ranges callee_def ON callee_def.symbol_id = gs.id
        \\JOIN documents callee_d ON callee_def.document_id = callee_d.id
        \\WHERE target_gs.id = ? AND callee_d.id != target_der.document_id
        \\ORDER BY callee_d.relative_path, gs.symbol
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindInt64(1, symbol_id);
    try stmt.bindInt64(2, @intCast(limit));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const symbol = stmt.columnText(0);
        const path = stmt.columnText(1);
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "{s}  ({s})", .{ common.short_name(symbol), path }));
    }
    return sections.none_if_empty(allocator, &lines);
}

fn affected(allocator: std.mem.Allocator, db: *sql.Db, symbol_id: i64, limit: usize) ![]const []const u8 {
    const sql_str =
        \\WITH RECURSIVE propagation(symbol_id, depth) AS (
        \\    SELECT ?, 0
        \\    UNION ALL
        \\    SELECT der.symbol_id, p.depth + 1
        \\    FROM propagation p
        \\    JOIN mentions m ON m.symbol_id = p.symbol_id AND m.role != 1
        \\    JOIN chunks c ON m.chunk_id = c.id
        \\    JOIN documents consumer_doc ON c.document_id = consumer_doc.id
        \\    JOIN defn_enclosing_ranges der ON der.document_id = consumer_doc.id
        \\    WHERE p.depth < 5 AND der.symbol_id != p.symbol_id
        \\)
        \\SELECT DISTINCT gs.symbol, def_d.relative_path, p.depth
        \\FROM propagation p
        \\JOIN global_symbols gs ON gs.id = p.symbol_id
        \\JOIN defn_enclosing_ranges der ON der.symbol_id = gs.id
        \\JOIN documents def_d ON der.document_id = def_d.id
        \\WHERE p.depth > 0
        \\ORDER BY p.depth, def_d.relative_path, gs.symbol
        \\LIMIT ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindInt64(1, symbol_id);
    try stmt.bindInt64(2, @intCast(limit));

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    while (try stmt.step()) {
        const symbol = stmt.columnText(0);
        const path = stmt.columnText(1);
        const depth = stmt.columnInt64(2);
        try lines.append(allocator, try std.fmt.allocPrint(allocator, "depth={d}  {s}  ({s})", .{
            depth,
            common.short_name(symbol),
            path,
        }));
    }
    return sections.none_if_empty(allocator, &lines);
}

fn def_context(allocator: std.mem.Allocator, db: *sql.Db, symbol_id: i64) ![]const []const u8 {
    const sql_str =
        \\SELECT gs.symbol, gs.display_name, def_d.relative_path,
        \\       der.start_line, der.end_line
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\JOIN documents def_d ON der.document_id = def_d.id
        \\WHERE gs.id = ?
    ;

    var stmt = try db.prepare(sql_str);
    defer stmt.deinit();
    try stmt.bindInt64(1, symbol_id);

    if (!try stmt.step()) {
        const line = try allocator.dupe(u8, "(symbol not found)");
        const lines = try allocator.alloc([]const u8, 1);
        lines[0] = line;
        return lines;
    }

    const symbol = stmt.columnText(0);
    const display_name = stmt.columnText(1);
    const path = stmt.columnText(2);
    const start = stmt.columnInt64(3);
    const end = stmt.columnInt64(4);
    const kind = symbols.infer_kind(symbol).toString();

    const member_sql =
        \\SELECT COUNT(*) FROM global_symbols gs
        \\WHERE gs.symbol LIKE ? AND gs.symbol != ?
    ;
    var member_stmt = try db.prepare(member_sql);
    defer member_stmt.deinit();
    const like_pattern = try std.fmt.allocPrint(allocator, "{s}%", .{symbol});
    defer allocator.free(like_pattern);
    try member_stmt.bindText(1, like_pattern);
    try member_stmt.bindText(2, symbol);
    var member_count: i64 = 0;
    if (try member_stmt.step()) member_count = member_stmt.columnInt64(0);

    const display = if (display_name.len > 0) display_name else "-";

    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |line| allocator.free(line);
        lines.deinit(allocator);
    }

    try lines.append(allocator, try std.fmt.allocPrint(allocator, "name={s}  kind={s}", .{ common.short_name(symbol), kind }));
    try lines.append(allocator, try std.fmt.allocPrint(allocator, "file={s}  lines={d}:{d}", .{ path, start + 1, end + 1 }));
    try lines.append(allocator, try std.fmt.allocPrint(allocator, "display_name={s}  members≈{d}", .{ display, member_count }));
    return try lines.toOwnedSlice(allocator);
}

fn wrap_symbol(comptime impl: *const fn (std.mem.Allocator, *sql.Db, i64, usize) anyerror![]const []const u8) sections.CheckFn {
    const S = struct {
        fn run(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, _: bool, _: ?[]const u8) ![]const []const u8 {
            return impl(allocator, db, bind_symbol_id, limit);
        }
    };
    return S.run;
}

fn wrap_symbol0(comptime impl: *const fn (std.mem.Allocator, *sql.Db, i64) anyerror![]const []const u8) sections.CheckFn {
    const S = struct {
        fn run(allocator: std.mem.Allocator, db: *sql.Db, _: usize, _: bool, _: ?[]const u8) ![]const []const u8 {
            return impl(allocator, db, bind_symbol_id);
        }
    };
    return S.run;
}

pub fn run_all(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    symbol_id: i64,
    limit: usize,
    priorities: ?[]const sections.Priority,
    budget: *sections.RowBudget,
    check_keys: ?[]const []const u8,
    per_check_limit: ?usize,
) ![]sections.RenderedSection {
    bind_symbol_id = symbol_id;

    const checks = [_]sections.Check{
        .{ .key = "consumer_files", .priority = .high, .title = "Consumer files (direct)", .run = wrap_symbol(consumer_files) },
        .{ .key = "dependencies", .priority = .high, .title = "Dependencies (cross-file)", .run = wrap_symbol(dependencies) },
        .{ .key = "affected", .priority = .low, .title = "Affected (transitive, coarse)", .run = wrap_symbol(affected) },
        .{ .key = "symbol_pressure", .priority = .low, .title = "Symbol pressure (loc x fan metrics)", .run = wrap_symbol0(symbol_pressure) },
        .{ .key = "def_context", .priority = .low, .title = "Definition context", .run = wrap_symbol0(def_context) },
    };

    return try sections.run_checks(allocator, &checks, db, limit, priorities, true, null, budget, check_keys, per_check_limit);
}
