const std = @import("std");
const sql = @import("sql.zig");
const symbols = @import("symbols.zig");
const paths = @import("paths.zig");

pub const QueryError = error{
    DatabaseError,
    NotFound,
    InvalidQuery,
};

pub const SymbolResult = struct { id: i64, symbol: []const u8, display_name: []const u8 };

pub const FileSymbolResult = struct { id: i64, symbol: []const u8, display_name: []const u8, start_line: ?i64, end_line: ?i64 };

/// Prefer real types/functions over nested typeLiteral fields; then shorter symbols.
const search_rank_sql =
    \\ ORDER BY CASE WHEN gs.symbol LIKE '%#typeLiteral%' THEN 1 ELSE 0 END, length(gs.symbol)
;

pub fn resolve_symbol(allocator: std.mem.Allocator, db: *sql.Db, name: []const u8, kind_filter: ?symbols.SymbolKind, limit: ?usize, path_scope: ?[]const u8) ![]const SymbolResult {
    const qualifier_parts = try symbols.parse_qualified_name(name, allocator);
    defer allocator.free(qualifier_parts.qualifier_parts);

    const search_name = if (qualifier_parts.qualifier_parts.len > 0) qualifier_parts.leaf else name;
    const escaped = try sql_escape_like(allocator, search_name);
    defer allocator.free(escaped);

    const like_patterns = try symbols.symbol_like_patterns(allocator, search_name);
    defer {
        for (like_patterns) |p| allocator.free(p);
        allocator.free(like_patterns);
    }

    const path_clause: paths.PathFilterResult = if (path_scope) |scope| try paths.path_filter_sql(allocator, db, scope, "d") else .{ .clause = "", .params = &.{} };

    const kind_clause = if (kind_filter) |kind| symbols.kind_sql_clause(kind) else "";

    var results: std.ArrayList(SymbolResult) = .empty;
    errdefer {
        for (results.items) |r| {
            allocator.free(r.symbol);
            allocator.free(r.display_name);
        }
        results.deinit(allocator);
    }

    // Build LIKE clause
    var like_clause_parts: std.ArrayList([]const u8) = .empty;
    defer {
        for (like_clause_parts.items) |p| allocator.free(p);
        like_clause_parts.deinit(allocator);
    }

    for (like_patterns) |_| {
        try like_clause_parts.append(allocator, try allocator.dupe(u8, "gs.symbol LIKE ? ESCAPE '\\'"));
    }

    const like_clause = try std.mem.join(allocator, " OR ", like_clause_parts.items);
    defer allocator.free(like_clause);

    // Build SQL query
    const sql_str = try std.fmt.allocPrint(allocator,
        \\SELECT DISTINCT gs.id, gs.symbol, gs.display_name
        \\FROM global_symbols gs
        \\LEFT JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\LEFT JOIN documents d ON der.document_id = d.id
        \\WHERE ({s}){s}{s}
        \\{s}{s}
    , .{ like_clause, path_clause.clause, kind_clause, search_rank_sql, if (limit != null and qualifier_parts.qualifier_parts.len == 0) "LIMIT ?" else "" });
    defer allocator.free(sql_str);

    // Execute query
    var stmt = db.prepare(sql_str) catch return QueryError.DatabaseError;
    defer stmt.deinit();

    // Bind LIKE pattern parameters
    var param_idx: i32 = 1;
    for (like_patterns) |pattern| {
        stmt.bindText(param_idx, pattern) catch return QueryError.DatabaseError;
        param_idx += 1;
    }

    // Bind path filter parameters if any
    for (path_clause.params) |param| {
        stmt.bindText(param_idx, param) catch return QueryError.DatabaseError;
        param_idx += 1;
    }

    // Bind limit parameter if present
    if (limit != null and qualifier_parts.qualifier_parts.len == 0) {
        stmt.bindInt64(param_idx, @intCast(limit.?)) catch return QueryError.DatabaseError;
    }

    while (stmt.step() catch false) {
        const id = stmt.columnInt64(0);
        const symbol = try allocator.dupe(u8, stmt.columnText(1));
        const display_name = try allocator.dupe(u8, stmt.columnText(2));

        try results.append(allocator, .{ .id = id, .symbol = symbol, .display_name = display_name });
    }

    if (results.items.len == 0) {
        const fallback_sql = try std.fmt.allocPrint(allocator,
            \\SELECT DISTINCT gs.id, gs.symbol, gs.display_name
            \\FROM global_symbols gs
            \\LEFT JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
            \\LEFT JOIN documents d ON der.document_id = d.id
            \\WHERE gs.symbol LIKE ? ESCAPE '\'{s}{s}
            \\{s}{s}
        , .{ path_clause.clause, kind_clause, search_rank_sql, if (limit != null and qualifier_parts.qualifier_parts.len == 0) "LIMIT ?" else "" });
        defer allocator.free(fallback_sql);

        const substr_pattern = try std.fmt.allocPrint(allocator, "%{s}%", .{escaped});
        defer allocator.free(substr_pattern);

        var stmt_fb = db.prepare(fallback_sql) catch return QueryError.DatabaseError;
        defer stmt_fb.deinit();

        stmt_fb.bindText(1, substr_pattern) catch return QueryError.DatabaseError;
        var fb_idx: c_int = 2;
        for (path_clause.params) |param| {
            stmt_fb.bindText(fb_idx, param) catch return QueryError.DatabaseError;
            fb_idx += 1;
        }
        if (limit != null and qualifier_parts.qualifier_parts.len == 0) {
            stmt_fb.bindInt64(fb_idx, @intCast(limit.?)) catch return QueryError.DatabaseError;
        }

        while (stmt_fb.step() catch false) {
            const symbol_text = stmt_fb.columnText(1);
            if (!symbol_matches_substring_search(symbol_text, search_name)) {
                continue;
            }
            const id = stmt_fb.columnInt64(0);
            const symbol = try allocator.dupe(u8, symbol_text);
            const display_name = try allocator.dupe(u8, stmt_fb.columnText(2));
            try results.append(allocator, .{ .id = id, .symbol = symbol, .display_name = display_name });
        }
    }

    // Apply qualifier filter if needed
    if (qualifier_parts.qualifier_parts.len > 0) {
        var filtered: std.ArrayList(SymbolResult) = .empty;
        errdefer {
            for (filtered.items) |r| {
                allocator.free(r.symbol);
                allocator.free(r.display_name);
            }
            filtered.deinit(allocator);
        }

        for (results.items) |r| {
            if (symbols.symbol_matches_qualifier(r.symbol, qualifier_parts.qualifier_parts, qualifier_parts.leaf)) {
                if (!symbols.is_parameter_symbol(r.symbol)) {
                    try filtered.append(allocator, .{ .id = r.id, .symbol = try allocator.dupe(u8, r.symbol), .display_name = try allocator.dupe(u8, r.display_name) });
                }
            } else {
                allocator.free(r.symbol);
                allocator.free(r.display_name);
            }
        }

        results.deinit(allocator);
        results = filtered;

        if (limit) |lim| {
            while (results.items.len > lim) {
                if (results.pop()) |last| {
                    allocator.free(last.symbol);
                    allocator.free(last.display_name);
                }
            }
        }
    }

    return results.toOwnedSlice(allocator);
}

pub fn resolve_file(allocator: std.mem.Allocator, db: *sql.Db, file_pattern: []const u8, path_scope: ?[]const u8) ![]const []const u8 {
    const pattern = std.mem.trim(u8, file_pattern, " \t");
    if (pattern.len == 0) return &.{};

    const escaped = try sql_escape_like(allocator, pattern);
    defer allocator.free(escaped);

    const basename = std.fs.path.basename(pattern);
    const escaped_basename = try sql_escape_like(allocator, basename);
    defer allocator.free(escaped_basename);

    var candidates: std.ArrayList([]const u8) = .empty;
    defer candidates.deinit(allocator);
    errdefer {
        for (candidates.items) |c| allocator.free(c);
    }

    // Try exact match first
    const exact_sql = "SELECT relative_path FROM documents WHERE relative_path = ?";
    var stmt = db.prepare(exact_sql) catch return &.{};
    defer stmt.deinit();

    stmt.bindText(1, pattern) catch {};
    while (stmt.step() catch false) {
        try candidates.append(allocator, try allocator.dupe(u8, stmt.columnText(0)));
    }

    // If pattern contains '/', try suffix match
    if (std.mem.indexOf(u8, pattern, "/") != null) {
        const suffix_sql = try std.fmt.allocPrint(allocator,
            \\SELECT relative_path FROM documents
            \\WHERE relative_path LIKE ? ESCAPE '\'
            \\   OR relative_path LIKE ? ESCAPE '\'
            \\ORDER BY relative_path
        , .{});
        defer allocator.free(suffix_sql);

        var stmt2 = db.prepare(suffix_sql) catch {
            return candidates.toOwnedSlice(allocator);
        };
        defer stmt2.deinit();

        const pattern1 = try std.fmt.allocPrint(allocator, "%/{s}", .{escaped});
        defer allocator.free(pattern1);
        const pattern2 = try std.fmt.allocPrint(allocator, "%{s}", .{escaped});
        defer allocator.free(pattern2);

        stmt2.bindText(1, pattern1) catch {};
        stmt2.bindText(2, pattern2) catch {};

        while (stmt2.step() catch false) {
            try candidates.append(allocator, try allocator.dupe(u8, stmt2.columnText(0)));
        }
    } else if (std.mem.indexOf(u8, pattern, ".") != null) {
        // Pattern with extension
        const ext_sql = try std.fmt.allocPrint(allocator,
            \\SELECT relative_path FROM documents
            \\WHERE relative_path = ?
            \\   OR relative_path LIKE ? ESCAPE '\'
            \\ORDER BY relative_path
        , .{});
        defer allocator.free(ext_sql);

        var stmt2 = db.prepare(ext_sql) catch {
            return candidates.toOwnedSlice(allocator);
        };
        defer stmt2.deinit();

        const pattern2 = try std.fmt.allocPrint(allocator, "%/{s}", .{escaped_basename});
        defer allocator.free(pattern2);

        stmt2.bindText(1, pattern) catch {};
        stmt2.bindText(2, pattern2) catch {};

        while (stmt2.step() catch false) {
            try candidates.append(allocator, try allocator.dupe(u8, stmt2.columnText(0)));
        }
    } else {
        // Bare name - try common extensions
        const extensions = [_][]const u8{ ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".py" };
        for (extensions) |ext| {
            const ext_sql = try std.fmt.allocPrint(allocator,
                \\SELECT relative_path FROM documents
                \\WHERE relative_path LIKE ? ESCAPE '\'
                \\ORDER BY relative_path
            , .{});
            defer allocator.free(ext_sql);

            var stmt2 = db.prepare(ext_sql) catch {
                continue;
            };
            defer stmt2.deinit();

            const pattern1 = try std.fmt.allocPrint(allocator, "%/{s}{s}", .{ escaped_basename, ext });
            defer allocator.free(pattern1);

            stmt2.bindText(1, pattern1) catch {};

            while (stmt2.step() catch false) {
                try candidates.append(allocator, try allocator.dupe(u8, stmt2.columnText(0)));
            }
        }

        // Try fuzzy match
        const fuzzy_sql =
            \\SELECT relative_path FROM documents WHERE relative_path LIKE ? ESCAPE '\'
        ;
        var stmt2 = db.prepare(fuzzy_sql) catch {
            return candidates.toOwnedSlice(allocator);
        };
        defer stmt2.deinit();

        const fuzzy_pattern = try std.fmt.allocPrint(allocator, "%{s}%", .{escaped});
        defer allocator.free(fuzzy_pattern);

        stmt2.bindText(1, fuzzy_pattern) catch {};

        while (stmt2.step() catch false) {
            const path = stmt2.columnText(0);
            const stem = std.fs.path.stem(path);
            if (std.mem.eql(u8, stem, pattern)) {
                try candidates.append(allocator, try allocator.dupe(u8, path));
            }
        }
    }

    // Deduplicate
    var unique = std.StringHashMap(void).init(allocator);
    defer unique.deinit();

    var deduped: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (deduped.items) |d| allocator.free(d);
        deduped.deinit(allocator);
    }

    for (candidates.items) |c| {
        if (!unique.contains(c)) {
            try unique.put(c, {});
            try deduped.append(allocator, try allocator.dupe(u8, c));
        }
    }

    // Free original candidates
    for (candidates.items) |c| allocator.free(c);

    // Apply path scope filter
    if (path_scope) |scope| {
        var filtered: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (filtered.items) |f| allocator.free(f);
            filtered.deinit(allocator);
        }

        for (deduped.items) |path| {
            if (paths.path_in_scope(path, scope)) {
                try filtered.append(allocator, try allocator.dupe(u8, path));
            }
        }

        for (deduped.items) |d| allocator.free(d);
        deduped.deinit(allocator);
        deduped = filtered;
    }

    return deduped.toOwnedSlice(allocator);
}

pub fn get_file_symbols(allocator: std.mem.Allocator, db: *sql.Db, relative_path: []const u8, limit: ?usize) ![]const FileSymbolResult {
    const sql_str = try std.fmt.allocPrint(allocator,
        \\SELECT gs.id, gs.symbol, gs.display_name, der.start_line, der.end_line
        \\FROM global_symbols gs
        \\JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\JOIN documents d ON der.document_id = d.id
        \\WHERE d.relative_path = ?
        \\ORDER BY der.start_line
        \\{s}
    , .{if (limit != null) "LIMIT ?" else ""});
    defer allocator.free(sql_str);

    var stmt = db.prepare(sql_str) catch return QueryError.DatabaseError;
    defer stmt.deinit();

    stmt.bindText(1, relative_path) catch {};
    if (limit) |lim| {
        stmt.bindInt64(2, @intCast(lim)) catch {};
    }

    var results: std.ArrayList(FileSymbolResult) = .empty;
    errdefer {
        for (results.items) |r| {
            allocator.free(r.symbol);
            allocator.free(r.display_name);
        }
        results.deinit(allocator);
    }

    while (stmt.step() catch false) {
        const id = stmt.columnInt64(0);
        const symbol = try allocator.dupe(u8, stmt.columnText(1));
        const display_name = try allocator.dupe(u8, stmt.columnText(2));
        const start_line = if (stmt.columnType(3) != .null) stmt.columnInt64(3) else null;
        const end_line = if (stmt.columnType(4) != .null) stmt.columnInt64(4) else null;

        try results.append(allocator, .{ .id = id, .symbol = symbol, .display_name = display_name, .start_line = start_line, .end_line = end_line });
    }

    return results.toOwnedSlice(allocator);
}

pub fn get_importer_paths(allocator: std.mem.Allocator, db: *sql.Db, symbol_ids: []const i64, exclude_path: []const u8, limit: ?usize) ![]const []const u8 {
    if (symbol_ids.len == 0) return &.{};

    var placeholders: std.ArrayList([]const u8) = .empty;
    defer {
        for (placeholders.items) |p| allocator.free(p);
        placeholders.deinit(allocator);
    }

    for (symbol_ids) |_| {
        try placeholders.append(allocator, try allocator.dupe(u8, "?"));
    }

    const placeholders_str = try std.mem.join(allocator, ",", placeholders.items);
    defer allocator.free(placeholders_str);

    const sql_str = try std.fmt.allocPrint(allocator,
        \\SELECT DISTINCT d.relative_path
        \\FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\JOIN documents d ON c.document_id = d.id
        \\WHERE m.symbol_id IN ({s}) AND m.role != 1 AND d.relative_path != ?
        \\ORDER BY d.relative_path
        \\{s}
    , .{ placeholders_str, if (limit != null) "LIMIT ?" else "" });
    defer allocator.free(sql_str);

    var stmt = db.prepare(sql_str) catch return QueryError.DatabaseError;
    defer stmt.deinit();

    var param_idx: usize = 1;
    for (symbol_ids) |id| {
        stmt.bindInt64(@intCast(param_idx), id) catch {};
        param_idx += 1;
    }
    stmt.bindText(@intCast(param_idx), exclude_path) catch {};

    if (limit) |lim| {
        stmt.bindInt64(@intCast(param_idx + 1), @intCast(lim)) catch {};
    }

    var results: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (results.items) |r| allocator.free(r);
        results.deinit(allocator);
    }

    while (stmt.step() catch false) {
        try results.append(allocator, try allocator.dupe(u8, stmt.columnText(0)));
    }

    return results.toOwnedSlice(allocator);
}

pub fn get_members(allocator: std.mem.Allocator, db: *sql.Db, symbol_id: i64) ![]const FileSymbolResult {
    const get_symbol_sql = "SELECT symbol FROM global_symbols WHERE id = ?";
    var stmt = db.prepare(get_symbol_sql) catch return QueryError.DatabaseError;
    defer stmt.deinit();

    stmt.bindInt64(1, symbol_id) catch {};

    if (!(stmt.step() catch false)) {
        return &.{};
    }

    const parent_symbol_slice = stmt.columnText(0);
    const parent_symbol = try allocator.dupe(u8, parent_symbol_slice);
    defer allocator.free(parent_symbol);
    const escaped_parent = try sql_escape_like(allocator, parent_symbol);
    defer allocator.free(escaped_parent);

    const members_sql =
        \\SELECT gs.id, gs.symbol, gs.display_name, der.start_line, der.end_line
        \\FROM global_symbols gs
        \\LEFT JOIN defn_enclosing_ranges der ON gs.id = der.symbol_id
        \\WHERE gs.symbol LIKE ? ESCAPE '\' AND gs.symbol != ?
        \\ORDER BY der.start_line, gs.symbol
        \\LIMIT 500
    ;

    var stmt2 = db.prepare(members_sql) catch return QueryError.DatabaseError;
    defer stmt2.deinit();

    const like_pattern = try std.fmt.allocPrint(allocator, "{s}%", .{escaped_parent});
    defer allocator.free(like_pattern);

    stmt2.bindText(1, like_pattern) catch {};
    stmt2.bindText(2, parent_symbol) catch {};

    var results: std.ArrayList(FileSymbolResult) = .empty;
    errdefer {
        for (results.items) |r| {
            allocator.free(r.symbol);
            allocator.free(r.display_name);
        }
        results.deinit(allocator);
    }

    while (stmt2.step() catch false) {
        const id = stmt2.columnInt64(0);
        const symbol = stmt2.columnText(1);

        if (std.mem.indexOf(u8, symbol, ").(") != null) {
            continue;
        }
        if (!is_direct_member(parent_symbol, symbol)) {
            continue;
        }

        const display_name = try allocator.dupe(u8, stmt2.columnText(2));
        const start_line = if (stmt2.columnType(3) != .null) stmt2.columnInt64(3) else null;
        const end_line = if (stmt2.columnType(4) != .null) stmt2.columnInt64(4) else null;

        try results.append(allocator, .{ .id = id, .symbol = try allocator.dupe(u8, symbol), .display_name = display_name, .start_line = start_line, .end_line = end_line });
    }

    return results.toOwnedSlice(allocator);
}

fn is_direct_member(parent_symbol: []const u8, member_symbol: []const u8) bool {
    if (!std.mem.startsWith(u8, member_symbol, parent_symbol)) return false;

    const suffix = member_symbol[parent_symbol.len..];
    if (suffix.len == 0) return false;

    if (std.mem.startsWith(u8, suffix, "typeLiteral")) {
        var i: usize = 11; // "typeLiteral".len
        while (i < suffix.len and std.ascii.isDigit(suffix[i])) {
            i += 1;
        }
        if (i >= suffix.len or suffix[i] != ':') {
            return false;
        }
        i += 1;
        const name_start = i;
        while (i < suffix.len and suffix[i] != '#' and suffix[i] != '.') {
            i += 1;
        }
        return i > name_start and i < suffix.len and suffix[i] == '.';
    }

    // Check pattern: [^#]+#
    var i: usize = 0;
    while (i < suffix.len and suffix[i] != '#') : (i += 1) {}
    if (i < suffix.len and i > 0) return true;

    // Check pattern: no ").(" and no "#"
    const head_end = std.mem.indexOf(u8, suffix, "().") orelse suffix.len;
    const head = suffix[0..head_end];
    return std.mem.indexOf(u8, head, "#") == null;
}

pub const DefLocation = struct { relative_path: []const u8, start_line: ?i64, end_line: ?i64 };

pub fn get_def_location(allocator: std.mem.Allocator, db: *sql.Db, symbol_id: i64) !?DefLocation {
    const def_loc_sql =
        \\SELECT d.relative_path, der.start_line, der.end_line
        \\FROM defn_enclosing_ranges der
        \\JOIN documents d ON der.document_id = d.id
        \\WHERE der.symbol_id = ?
    ;

    var stmt = db.prepare(def_loc_sql) catch return QueryError.DatabaseError;
    defer stmt.deinit();

    stmt.bindInt64(1, symbol_id) catch {};

    if (stmt.step() catch false) {
        const relative_path = try allocator.dupe(u8, stmt.columnText(0));
        const start_line = if (stmt.columnType(1) != .null) stmt.columnInt64(1) else null;
        const end_line = if (stmt.columnType(2) != .null) stmt.columnInt64(2) else null;

        return .{ .relative_path = relative_path, .start_line = start_line, .end_line = end_line };
    }

    return null;
}

pub fn resolve_document_path(allocator: std.mem.Allocator, db: *sql.Db, symbol_str: []const u8) !?[]const u8 {
    const extracted = symbols.extract_file_path_from_symbol(symbol_str) orelse return null;

    // Try exact match
    const exact_sql = "SELECT relative_path FROM documents WHERE relative_path = ?";
    var stmt = db.prepare(exact_sql) catch return null;
    defer stmt.deinit();

    stmt.bindText(1, extracted) catch {};

    if (stmt.step() catch false) {
        return try allocator.dupe(u8, stmt.columnText(0));
    }

    // Try basename match
    const basename = std.fs.path.basename(extracted);
    const escaped_basename = try sql_escape_like(allocator, basename);
    defer allocator.free(escaped_basename);

    const basename_sql = "SELECT relative_path FROM documents WHERE relative_path LIKE ? ESCAPE '\\'";
    var stmt2 = db.prepare(basename_sql) catch return extracted;
    defer stmt2.deinit();

    const pattern = try std.fmt.allocPrint(allocator, "%{s}", .{escaped_basename});
    defer allocator.free(pattern);

    stmt2.bindText(1, pattern) catch {};

    var matches: std.ArrayList([]const u8) = .empty;
    defer {
        for (matches.items) |m| allocator.free(m);
        matches.deinit(allocator);
    }

    while (stmt2.step() catch false) {
        try matches.append(allocator, try allocator.dupe(u8, stmt2.columnText(0)));
    }

    if (matches.items.len == 0) return extracted;

    // Check suffix matches
    var suffix_matches: std.ArrayList([]const u8) = .empty;
    defer suffix_matches.deinit(allocator);

    for (matches.items) |m| {
        if (std.mem.endsWith(u8, m, extracted)) {
            try suffix_matches.append(allocator, m);
        }
    }

    if (suffix_matches.items.len == 1) {
        return try allocator.dupe(u8, suffix_matches.items[0]);
    }
    if (matches.items.len == 1) {
        return try allocator.dupe(u8, matches.items[0]);
    }
    if (suffix_matches.items.len > 0) {
        return try allocator.dupe(u8, suffix_matches.items[0]);
    }

    return try allocator.dupe(u8, matches.items[0]);
}

pub fn symbol_external_ref_count(db: *sql.Db, symbol_id: i64) !usize {
    const def_sql = "SELECT document_id FROM defn_enclosing_ranges WHERE symbol_id = ? LIMIT 1";
    var stmt = db.prepare(def_sql) catch return 0;
    defer stmt.deinit();

    stmt.bindInt64(1, symbol_id) catch {};

    var exclude_doc: i64 = -1;
    if (stmt.step() catch false) {
        exclude_doc = stmt.columnInt64(0);
    }

    const count_sql =
        \\SELECT COUNT(DISTINCT c.document_id)
        \\FROM mentions m
        \\JOIN chunks c ON m.chunk_id = c.id
        \\WHERE m.symbol_id = ? AND m.role != 1 AND c.document_id != ?
    ;

    var stmt2 = db.prepare(count_sql) catch return 0;
    defer stmt2.deinit();

    stmt2.bindInt64(1, symbol_id) catch {};
    stmt2.bindInt64(2, exclude_doc) catch {};

    if (stmt2.step() catch false) {
        return @intCast(stmt2.columnInt64(0));
    }

    return 0;
}

fn symbol_matches_substring_search(symbol: []const u8, search_name: []const u8) bool {
    const tail = if (std.mem.lastIndexOf(u8, symbol, "/")) |i| symbol[i + 1 ..] else symbol;
    if (std.mem.indexOf(u8, tail, search_name) != null) {
        return true;
    }
    return std.mem.indexOf(u8, symbols.extract_leaf_name(symbol), search_name) != null;
}

fn sql_escape_like(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    for (s) |c| {
        if (c == '%' or c == '_' or c == '\\') {
            try result.append(allocator, '\\');
        }
        try result.append(allocator, c);
    }

    return result.toOwnedSlice(allocator);
}
