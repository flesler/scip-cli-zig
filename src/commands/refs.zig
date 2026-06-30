const std = @import("std");
const session = @import("../session.zig");
const queries = @import("../queries.zig");
const output = @import("../output.zig");
const paths = @import("../paths.zig");
const source = @import("../source.zig");
const symbols = @import("../symbols.zig");
const sql = @import("../sql.zig");

pub const RefResult = struct { path: []const u8, line: usize };
const ChunkInfo = struct { chunk_id: i64, start_line: ?i64, end_line: ?i64 };
const DocInfo = struct { path: []const u8, chunks: std.ArrayList(ChunkInfo) };

pub fn main(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    if (args.len == 0) {
        std.debug.print("Error: refs requires at least one symbol name\n", .{});
        std.process.exit(1);
    }

    var sess = try session.setup(allocator);
    defer sess.deinit(allocator);

    var path_scope: ?[]const u8 = null;
    var limit: usize = 10;
    var paths_only = false;
    var symbol_names: std.ArrayList([]const u8) = .empty;
    defer symbol_names.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--path")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --path requires a value\n", .{});
                std.process.exit(1);
            }
            path_scope = try paths.normalize_path_scope(allocator, args[i], sess.project_root);
        } else if (std.mem.eql(u8, arg, "--limit")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --limit requires a value\n", .{});
                std.process.exit(1);
            }
            limit = std.fmt.parseInt(usize, args[i], 10) catch {
                std.debug.print("Error: --limit must be a positive integer\n", .{});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--paths-only")) {
            paths_only = true;
        } else {
            try symbol_names.append(allocator, try allocator.dupe(u8, arg));
        }
        i += 1;
    }
    defer {
        for (symbol_names.items) |s| allocator.free(s);
    }

    // Resolve symbols
    var groups: std.ArrayList(struct { query_name: []const u8, symbols: []const queries.SymbolResult }) = .empty;
    defer {
        for (groups.items) |g| {
            for (g.symbols) |s| {
                allocator.free(s.symbol);
                allocator.free(s.display_name);
            }
            allocator.free(g.symbols);
        }
        groups.deinit(allocator);
    }

    for (symbol_names.items) |query_name| {
        const resolved = try queries.resolve_symbol(allocator, sess.db, query_name, null, limit + 1, path_scope);
        if (resolved.len == 0) {
            std.debug.print("Symbol '{s}' not found\n", .{query_name});
            continue;
        }
        const trimmed = if (resolved.len > limit) resolved[0..limit] else resolved;
        try output.warn_ambiguous_refs(allocator, sess.db, query_name, trimmed);
        try groups.append(allocator, .{ .query_name = query_name, .symbols = trimmed });
    }

    // Get references
    const RefGroup = struct { label: []const u8, refs: []const RefResult, query_name: []const u8 };
    var all_refs: std.ArrayList(RefGroup) = .empty;
    defer {
        for (all_refs.items) |r| {
            allocator.free(r.label);
            for (r.refs) |ref| {
                allocator.free(ref.path);
            }
            allocator.free(r.refs);
        }
        all_refs.deinit(allocator);
    }

    for (groups.items) |group| {
        for (group.symbols) |sym| {
            const refs = try get_exact_refs(allocator, sess.db, sym.id, sess.project_root, limit, path_scope);
            if (refs.len > 0) {
                const label = try output.symbol_output_label(allocator, group.query_name, sym.symbol, group.symbols.len);
                try all_refs.append(allocator, .{ .label = label, .refs = refs, .query_name = group.query_name });
            }
        }
    }

    if (all_refs.items.len == 0) {
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(allocator);
        for (symbol_names.items) |n| {
            try names.append(allocator, try std.fmt.allocPrint(allocator, "'{s}'", .{n}));
        }
        defer for (names.items) |n| allocator.free(n);
        const joined = try std.mem.join(allocator, ", ", names.items);
        defer allocator.free(joined);
        std.debug.print("No references found for {s}\n", .{joined});
        std.process.exit(1);
    }

    if (paths_only) {
        var unique_paths = std.StringHashMap(void).init(allocator);
        defer unique_paths.deinit();

        for (all_refs.items) |group| {
            for (group.refs) |ref| {
                try unique_paths.put(ref.path, {});
            }
        }

        var sorted_paths: std.ArrayList([]const u8) = .empty;
        defer sorted_paths.deinit(allocator);

        var iter = unique_paths.iterator();
        while (iter.next()) |entry| {
            try sorted_paths.append(allocator, entry.key_ptr.*);
        }

        std.mem.sort([]const u8, sorted_paths.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        for (sorted_paths.items) |path| {
            if (paths.path_in_scope(path, path_scope)) {
                output.print(io, "{s}\n", .{path});
            }
        }
        return;
    }

    const show_headers = all_refs.items.len > 1;
    for (all_refs.items) |group| {
        output.maybe_print_symbol_header(io, group.label, show_headers);
        var seen = std.StringHashMap(void).init(allocator);
        defer seen.deinit();

        for (group.refs) |ref| {
            const key = try std.fmt.allocPrint(allocator, "{s}:{d}", .{ ref.path, ref.line });
            defer allocator.free(key);

            if (!seen.contains(key) and paths.path_in_scope(ref.path, path_scope)) {
                try seen.put(key, {});
                output.print(io, "{s}:{d}\n", .{ ref.path, ref.line });
            }
        }
    }
}

fn get_exact_refs(allocator: std.mem.Allocator, db: *sql.Db, symbol_id: i64, project_root: []const u8, max_refs: usize, path_scope: ?[]const u8) ![]const RefResult {
    const sym_row_sql = "SELECT symbol FROM global_symbols WHERE id = ?";
    var stmt = db.prepare(sym_row_sql) catch return &.{};
    defer stmt.deinit();

    stmt.bindInt64(1, symbol_id) catch return &.{};

    if (!(stmt.step() catch false)) {
        return &.{};
    }

    const symbol_str = stmt.columnText(0);
    const leaf = symbols.extract_leaf_name(symbol_str);

    const path_clause: paths.PathFilterResult = if (path_scope) |scope| try paths.path_filter_sql(allocator, db, scope, "d") else .{ .clause = "", .params = &.{} };

    const batch_size = @max(max_refs * 3, 20);
    var sql_offset: usize = 0;
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    var results: std.ArrayList(RefResult) = .empty;
    errdefer {
        for (results.items) |r| allocator.free(r.path);
        results.deinit(allocator);
    }

    while (results.items.len <= max_refs) {
        const chunks_sql = try std.fmt.allocPrint(allocator,
            \\SELECT c.id, c.document_id, c.start_line, c.end_line, d.relative_path
            \\FROM mentions m
            \\JOIN chunks c ON m.chunk_id = c.id
            \\JOIN documents d ON c.document_id = d.id
            \\WHERE m.symbol_id = ? AND m.role != 1{s}
            \\ORDER BY d.relative_path, c.start_line
            \\LIMIT ? OFFSET ?
        , .{path_clause.clause});
        defer allocator.free(chunks_sql);

        var stmt2 = db.prepare(chunks_sql) catch break;
        defer stmt2.deinit();

        stmt2.bindInt64(1, symbol_id) catch break;
        var param_idx: c_int = 2;
        for (path_clause.params) |p| {
            stmt2.bindText(param_idx, p) catch break;
            param_idx += 1;
        }
        stmt2.bindInt64(param_idx, @intCast(batch_size)) catch break;
        stmt2.bindInt64(param_idx + 1, @intCast(sql_offset)) catch break;

        var chunks: std.ArrayList(struct { chunk_id: i64, doc_id: i64, start_line: ?i64, end_line: ?i64, rel_path: []const u8 }) = .empty;
        defer {
            for (chunks.items) |c| allocator.free(c.rel_path);
            chunks.deinit(allocator);
        }

        while (stmt2.step() catch false) {
            const chunk_id = stmt2.columnInt64(0);
            const doc_id = stmt2.columnInt64(1);
            const start_line = if (stmt2.columnType(2) != .null) stmt2.columnInt64(2) else null;
            const end_line = if (stmt2.columnType(3) != .null) stmt2.columnInt64(3) else null;
            const rel_path = try allocator.dupe(u8, stmt2.columnText(4));
            try chunks.append(allocator, .{ .chunk_id = chunk_id, .doc_id = doc_id, .start_line = start_line, .end_line = end_line, .rel_path = rel_path });
        }

        if (chunks.items.len == 0) break;

        sql_offset += chunks.items.len;

        // Group by document
        var by_doc = std.AutoHashMap(i64, DocInfo).init(allocator);
        defer {
            var iter = by_doc.valueIterator();
            while (iter.next()) |val| {
                allocator.free(val.path);
                val.chunks.deinit(allocator);
            }
            by_doc.deinit();
        }

        for (chunks.items) |chunk| {
            const gop = try by_doc.getOrPut(chunk.doc_id);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .path = try allocator.dupe(u8, chunk.rel_path), .chunks = .empty };
            }
            try gop.value_ptr.chunks.append(allocator, .{ .chunk_id = chunk.chunk_id, .start_line = chunk.start_line, .end_line = chunk.end_line });
        }

        const refs = try refs_from_chunk_groups(allocator, &by_doc, project_root, leaf);
        defer {
            for (refs) |r| allocator.free(r.path);
            allocator.free(refs);
        }

        for (refs) |ref| {
            const key = try std.fmt.allocPrint(allocator, "{s}:{d}", .{ ref.path, ref.line });
            defer allocator.free(key);

            if (!seen.contains(key)) {
                try seen.put(key, {});
                try results.append(allocator, .{ .path = try allocator.dupe(u8, ref.path), .line = ref.line });
                if (results.items.len > max_refs) break;
            }
        }

        if (results.items.len > max_refs or chunks.items.len < batch_size) break;
    }

    if (results.items.len > max_refs) {
        const trimmed = results.items[0..max_refs];
        const result = try allocator.dupe(RefResult, trimmed);
        for (results.items) |r| allocator.free(r.path);
        results.deinit(allocator);
        std.mem.sort(RefResult, result, {}, refResultLessThan);
        return result;
    }

    std.mem.sort(RefResult, results.items, {}, refResultLessThan);
    return results.toOwnedSlice(allocator);
}

fn refResultLessThan(_: void, a: RefResult, b: RefResult) bool {
    const path_order = std.mem.order(u8, a.path, b.path);
    if (path_order != .eq) return path_order == .lt;
    return a.line < b.line;
}

fn refs_from_chunk_groups(allocator: std.mem.Allocator, by_doc: *std.AutoHashMap(i64, DocInfo), project_root: []const u8, leaf: []const u8) ![]const RefResult {
    var results: std.ArrayList(RefResult) = .empty;
    errdefer {
        for (results.items) |r| allocator.free(r.path);
        results.deinit(allocator);
    }

    var iter = by_doc.iterator();
    while (iter.next()) |entry| {
        const info = entry.value_ptr.*;
        const rel_path = info.path;
        const chunks_list = info.chunks.items;

        if (chunks_list.len == 0) continue;

        var min_line: ?i64 = null;
        var max_line: ?i64 = null;
        var all_single_line = true;

        for (chunks_list) |chunk| {
            if (chunk.start_line) |sl| {
                min_line = if (min_line) |m| @min(m, sl) else sl;
                if (chunk.end_line) |el| {
                    max_line = if (max_line) |m| @max(m, el) else el;
                    if (el != sl) all_single_line = false;
                } else {
                    all_single_line = false;
                }
            }
        }

        if (all_single_line) {
            for (chunks_list) |chunk| {
                if (chunk.start_line) |sl| {
                    try results.append(allocator, .{ .path = try allocator.dupe(u8, rel_path), .line = @intCast(sl + 1) });
                }
            }
            continue;
        }

        const lines = try source.read_source_lines(allocator, project_root, rel_path, if (min_line) |m| @intCast(m) else null, if (max_line) |m| @intCast(m) else null);
        if (lines == null) {
            for (chunks_list) |chunk| {
                if (chunk.start_line) |sl| {
                    try results.append(allocator, .{ .path = try allocator.dupe(u8, rel_path), .line = @intCast(sl + 1) });
                }
            }
            continue;
        }

        const lines_owned = lines.?;
        defer {
            for (lines_owned) |l| allocator.free(l);
            allocator.free(lines_owned);
        }

        for (chunks_list) |chunk| {
            if (chunk.start_line) |sl| {
                const offset: usize = @intCast(min_line.?);
                var found = false;
                const end = if (chunk.end_line) |el| @min(@as(usize, @intCast(el)) - offset + 1, lines_owned.len) else lines_owned.len;
                var line_idx: usize = @as(usize, @intCast(sl)) - offset;
                while (line_idx < end) : (line_idx += 1) {
                    if (leaf_appears_on_line(leaf, lines_owned[line_idx])) {
                        try results.append(allocator, .{ .path = try allocator.dupe(u8, rel_path), .line = line_idx + offset + 1 });
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    try results.append(allocator, .{ .path = try allocator.dupe(u8, rel_path), .line = @as(usize, @intCast(sl)) + 1 });
                }
            }
        }
    }

    return results.toOwnedSlice(allocator);
}

fn leaf_appears_on_line(leaf: []const u8, line: []const u8) bool {
    if (leaf.len == 0) return false;
    if (std.mem.indexOf(u8, line, leaf)) |pos| {
        const before_ok = pos == 0 or !is_identifier_char(line[pos - 1]);
        const after_ok = pos + leaf.len >= line.len or !is_identifier_char(line[pos + leaf.len]);
        return before_ok and after_ok;
    }
    return false;
}

fn is_identifier_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c == '`';
}
