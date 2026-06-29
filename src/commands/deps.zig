const std = @import("std");
const sql = @import("../sql.zig");
const session = @import("../session.zig");
const queries = @import("../queries.zig");
const output = @import("../output.zig");
const paths = @import("../paths.zig");
const symbols = @import("../symbols.zig");

pub fn main(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var path_arg: ?[]const u8 = null;
    var limit: usize = 10;
    var paths_only = false;
    var target: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--path")) {
            if (i + 1 < args.len) {
                i += 1;
                path_arg = args[i];
            } else {
                std.debug.print("Error: --path requires a value\n", .{});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--limit")) {
            if (i + 1 < args.len) {
                i += 1;
                limit = std.fmt.parseInt(usize, args[i], 10) catch {
                    std.debug.print("Error: --limit requires a number\n", .{});
                    std.process.exit(1);
                };
            } else {
                std.debug.print("Error: --limit requires a value\n", .{});
                std.process.exit(1);
            }
        } else if (std.mem.eql(u8, arg, "--paths-only")) {
            paths_only = true;
        } else {
            // Positional argument: target
            target = args[i];
        }
        i += 1;
    }

    if (target == null) {
        std.debug.print("Error: deps requires a target\n", .{});
        std.process.exit(1);
    }

    // Setup session
    var sess = try session.setup(allocator, io);
    defer sess.deinit(allocator);

    // Resolve path scope
    const path_scope = if (path_arg) |p| try paths.normalize_path_scope(allocator, p, sess.project_root) else null;
    defer if (path_scope) |ps| allocator.free(ps);

    // Check if target is a file or symbol
    const is_file = std.mem.endsWith(u8, target.?, ".ts") or
                    std.mem.endsWith(u8, target.?, ".tsx") or
                    std.mem.endsWith(u8, target.?, ".js") or
                    std.mem.endsWith(u8, target.?, ".jsx") or
                    std.mem.endsWith(u8, target.?, ".py");

    var deps_list: std.ArrayList(Dep) = .empty;
    defer {
        for (deps_list.items) |dep| {
            allocator.free(dep.symbol);
            allocator.free(dep.display_name);
            if (dep.def_path) |p| allocator.free(p);
        }
        deps_list.deinit(allocator);
    }

    if (is_file) {
        // Get deps from file
        const resolved_files = try queries.resolve_file(allocator, sess.db, target.?, path_scope);
        defer {
            for (resolved_files) |f| allocator.free(f);
            allocator.free(resolved_files);
        }

        if (resolved_files.len == 0) {
            std.debug.print("Error: File '{s}' not found\n", .{target.?});
            std.process.exit(1);
        }

        const file_path = resolved_files[0];

        // Get document ID
        const doc_id = blk: {
            const sql_str = "SELECT id FROM documents WHERE relative_path = ?";
            var stmt = sess.db.prepare(sql_str) catch {
                std.debug.print("Error: Could not query document\n", .{});
                std.process.exit(1);
            };
            defer stmt.deinit();

            stmt.bindText(1, file_path) catch {
                std.debug.print("Error: Could not bind parameter\n", .{});
                std.process.exit(1);
            };

            if (stmt.step() catch false) {
                break :blk stmt.columnInt64(0);
            } else {
                std.debug.print("Error: Document not found\n", .{});
                std.process.exit(1);
            }
        };

        // Get mentions from this file
        const mentions_sql =
            \\SELECT gs.symbol, gs.display_name, der.relative_path, der.start_line
            \\FROM mentions m
            \\JOIN chunks c ON m.chunk_id = c.id
            \\JOIN global_symbols gs ON m.symbol_id = gs.id
            \\LEFT JOIN (
            \\    SELECT der2.symbol_id, d.relative_path, der2.start_line
            \\    FROM defn_enclosing_ranges der2
            \\    JOIN documents d ON der2.document_id = d.id
            \\) der ON der.symbol_id = gs.id
            \\WHERE c.document_id = ?
            \\  AND m.role != 1
            \\  AND gs.id NOT IN (
            \\      SELECT der3.symbol_id FROM defn_enclosing_ranges der3
            \\      WHERE der3.document_id = ?
            \\  )
            \\ORDER BY gs.symbol
            \\LIMIT ?
        ;

        var stmt = sess.db.prepare(mentions_sql) catch {
            std.debug.print("Error: Could not query dependencies\n", .{});
            std.process.exit(1);
        };
        defer stmt.deinit();

        stmt.bindInt64(1, doc_id) catch {};
        stmt.bindInt64(2, doc_id) catch {};
        stmt.bindInt64(3, @intCast(limit + 1)) catch {};

        while (stmt.step() catch false) {
            const symbol = try allocator.dupe(u8, stmt.columnText(0));
            const display_name = if (stmt.columnType(1) != .null) try allocator.dupe(u8, stmt.columnText(1)) else try allocator.dupe(u8, "");
            const def_path = if (stmt.columnType(2) != .null) try allocator.dupe(u8, stmt.columnText(2)) else null;
            const def_line = if (stmt.columnType(3) != .null) stmt.columnInt64(3) else null;

            try deps_list.append(allocator, .{
                .symbol = symbol,
                .display_name = display_name,
                .def_path = def_path,
                .def_line = def_line,
            });
        }
    } else {
        // Get deps from symbol
        const sym = try session.resolve_one_symbol(allocator, sess.db, target.?, null, path_scope);
        defer {
            allocator.free(sym.symbol);
            allocator.free(sym.display_name);
        }

        // Get definition location
        const def_loc = try queries.get_def_location(allocator, sess.db, sym.id);
        if (def_loc == null) {
            std.debug.print("No definition found for '{s}'\n", .{target.?});
            std.process.exit(1);
        }

        const def_path = def_loc.?.relative_path;
        const start_line = def_loc.?.start_line orelse 0;
        const end_line = def_loc.?.end_line orelse start_line;

        // Get document ID for definition
        const doc_id = blk: {
            const sql_str = "SELECT id FROM documents WHERE relative_path = ?";
            var stmt = sess.db.prepare(sql_str) catch {
                std.debug.print("Error: Could not query document\n", .{});
                std.process.exit(1);
            };
            defer stmt.deinit();

            stmt.bindText(1, def_path) catch {
                std.debug.print("Error: Could not bind parameter\n", .{});
                std.process.exit(1);
            };

            if (stmt.step() catch false) {
                break :blk stmt.columnInt64(0);
            } else {
                std.debug.print("Error: Document not found\n", .{});
                std.process.exit(1);
            }
        };

        // Get mentions in chunks that overlap with definition
        const mentions_sql =
            \\SELECT gs.symbol, gs.display_name, der.relative_path, der.start_line
            \\FROM mentions m
            \\JOIN chunks c ON m.chunk_id = c.id
            \\JOIN global_symbols gs ON m.symbol_id = gs.id
            \\LEFT JOIN (
            \\    SELECT der2.symbol_id, d.relative_path, der2.start_line
            \\    FROM defn_enclosing_ranges der2
            \\    JOIN documents d ON der2.document_id = d.id
            \\) der ON der.symbol_id = gs.id
            \\WHERE c.document_id = ?
            \\  AND c.start_line <= ?
            \\  AND c.end_line >= ?
            \\  AND m.role != 1
            \\  AND gs.id != ?
            \\ORDER BY gs.symbol
            \\LIMIT ?
        ;

        var stmt = sess.db.prepare(mentions_sql) catch {
            std.debug.print("Error: Could not query dependencies\n", .{});
            std.process.exit(1);
        };
        defer stmt.deinit();

        stmt.bindInt64(1, doc_id) catch {};
        stmt.bindInt64(2, end_line) catch {};
        stmt.bindInt64(3, start_line) catch {};
        stmt.bindInt64(4, sym.id) catch {};
        stmt.bindInt64(5, @intCast(limit + 1)) catch {};

        while (stmt.step() catch false) {
            const symbol = try allocator.dupe(u8, stmt.columnText(0));
            const display_name = if (stmt.columnType(1) != .null) try allocator.dupe(u8, stmt.columnText(1)) else try allocator.dupe(u8, "");
            const dep_def_path = if (stmt.columnType(2) != .null) try allocator.dupe(u8, stmt.columnText(2)) else null;
            const dep_def_line = if (stmt.columnType(3) != .null) stmt.columnInt64(3) else null;

            try deps_list.append(allocator, .{
                .symbol = symbol,
                .display_name = display_name,
                .def_path = dep_def_path,
                .def_line = dep_def_line,
            });
        }
    }

    if (deps_list.items.len == 0) {
        std.debug.print("No dependencies found for '{s}'\n", .{target.?});
        std.process.exit(1);
    }

    if (paths_only) {
        var seen_paths = std.StringHashMap(void).init(allocator);
        defer seen_paths.deinit();

        for (deps_list.items) |dep| {
            if (dep.def_path) |p| {
                if (paths.path_in_scope(p, path_scope)) {
                    try seen_paths.put(p, {});
                }
            }
        }

        if (seen_paths.count() == 0) {
            std.debug.print("No dependency files found for '{s}'\n", .{target.?});
            std.process.exit(1);
        }

        var sorted_paths: std.ArrayList([]const u8) = .empty;
        defer sorted_paths.deinit(allocator);

        var iter = seen_paths.keyIterator();
        while (iter.next()) |key| {
            try sorted_paths.append(allocator, key.*);
        }

        std.mem.sort([]const u8, sorted_paths.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lessThan);

        for (sorted_paths.items) |path| {
            output.print(io, "{s}\n", .{path});
        }
        return;
    }

    const trimmed = if (deps_list.items.len > limit) deps_list.items[0..limit] else deps_list.items;

    for (trimmed) |dep| {
        const name = if (dep.display_name.len > 0) dep.display_name else blk: {
            const leaf = symbols.extract_leaf_name(dep.symbol);
            break :blk leaf;
        };
        defer if (dep.display_name.len == 0) allocator.free(name);

        if (dep.def_path) |p| {
            if (paths.path_in_scope(p, path_scope)) {
                const line = if (dep.def_line) |l| l + 1 else 1;
                output.print(io, "{s}:{d}  {s}\n", .{p, line, name});
            }
        } else {
            output.print(io, "{s}\n", .{name});
        }
    }
}

const Dep = struct {
    symbol: []const u8,
    display_name: []const u8,
    def_path: ?[]const u8,
    def_line: ?i64,
};
