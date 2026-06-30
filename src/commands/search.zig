const std = @import("std");
const sql = @import("../sql.zig");
const session = @import("../session.zig");
const queries = @import("../queries.zig");
const output = @import("../output.zig");
const paths = @import("../paths.zig");
const symbols = @import("../symbols.zig");
const source = @import("../source.zig");

pub fn main(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var path_arg: ?[]const u8 = null;
    var limit: usize = 10;
    var names_only = false;
    var paths_only = false;
    var kind_filter: ?symbols.SymbolKind = null;
    var patterns: std.ArrayList([]const u8) = .empty;
    defer {
        for (patterns.items) |p| allocator.free(p);
        patterns.deinit(allocator);
    }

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
        } else if (std.mem.eql(u8, arg, "--names-only")) {
            names_only = true;
        } else if (std.mem.eql(u8, arg, "--paths-only")) {
            paths_only = true;
        } else if (std.mem.eql(u8, arg, "--kind")) {
            if (i + 1 < args.len) {
                i += 1;
                kind_filter = symbols.SymbolKind.parseFilter(args[i]) orelse {
                    std.debug.print("Error: invalid --kind '{s}'\n", .{args[i]});
                    std.process.exit(2);
                };
            } else {
                std.debug.print("Error: --kind requires a value\n", .{});
                std.process.exit(1);
            }
        } else {
            // Positional argument: pattern
            try patterns.append(allocator, try allocator.dupe(u8, arg));
        }
        i += 1;
    }

    if (patterns.items.len == 0) {
        std.debug.print("Error: search requires at least one pattern\n", .{});
        std.process.exit(1);
    }

    // Setup session
    var sess = try session.setup(allocator);
    defer sess.deinit(allocator);

    // Resolve path scope
    const path_scope = if (path_arg) |p| try paths.normalize_path_scope(allocator, p, sess.project_root) else null;
    defer if (path_scope) |ps| allocator.free(ps);

    // Search for symbols
    var all_results: std.ArrayList(SearchResult) = .empty;
    defer {
        for (all_results.items) |r| {
            allocator.free(r.file_path);
            allocator.free(r.kind);
            allocator.free(r.name);
        }
        all_results.deinit(allocator);
    }

    for (patterns.items) |pattern| {
        const resolved = try queries.resolve_symbol(allocator, sess.db, pattern, kind_filter, limit + 1, path_scope);
        defer {
            for (resolved) |r| {
                allocator.free(r.symbol);
                allocator.free(r.display_name);
            }
            allocator.free(resolved);
        }

        const trimmed = if (resolved.len > limit) resolved[0..limit] else resolved;

        for (trimmed) |sym| {
            const loc = try source.resolve_def_location(allocator, sess.db, sess.project_root, sym.id, sym.symbol);
            const file_path = if (loc) |l| try allocator.dupe(u8, l.relative_path) else blk: {
                const doc_path = try queries.resolve_document_path(allocator, sess.db, sym.symbol);
                break :blk if (doc_path) |p| p else try allocator.dupe(u8, "?");
            };

            const kind = symbols.infer_kind(sym.symbol);
            const kind_str = try allocator.dupe(u8, @tagName(kind));

            const name = try allocator.dupe(u8, symbols.extract_leaf_name(sym.symbol));

            try all_results.append(allocator, .{
                .file_path = file_path,
                .line = if (loc) |l| if (l.start_line) |sl| @as(?usize, @intCast(sl)) else null else null,
                .kind = kind_str,
                .name = name,
            });

            // Free the DefLocation's relative_path
            if (loc) |l| {
                allocator.free(l.relative_path);
            }
        }
    }

    if (all_results.items.len == 0) {
        std.debug.print("No symbols found\n", .{});
        std.process.exit(1);
    }

    if (paths_only) {
        var seen_paths = std.StringHashMap(void).init(allocator);
        defer seen_paths.deinit();

        for (all_results.items) |r| {
            if (!std.mem.eql(u8, r.file_path, "?")) {
                try seen_paths.put(r.file_path, {});
            }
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

    if (names_only) {
        for (all_results.items) |r| {
            output.print(io, "{s}\n", .{r.name});
        }
        return;
    }

    for (all_results.items) |r| {
        if (r.line) |line| {
            output.print(io, "{s}:{d} {s} {s}\n", .{ r.file_path, line + 1, r.kind, r.name });
        } else {
            output.print(io, "{s}:? {s} {s}\n", .{ r.file_path, r.kind, r.name });
        }
    }
}

const SearchResult = struct {
    file_path: []const u8,
    line: ?usize,
    kind: []const u8,
    name: []const u8,
};
