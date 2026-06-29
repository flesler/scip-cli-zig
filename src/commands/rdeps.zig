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
    var file_arg: ?[]const u8 = null;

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
        } else {
            // Positional argument: file
            file_arg = args[i];
        }
        i += 1;
    }

    if (file_arg == null) {
        std.debug.print("Error: rdeps requires a file path\n", .{});
        std.process.exit(1);
    }

    // Setup session
    var sess = try session.setup(allocator, io);
    defer sess.deinit(allocator);

    // Resolve path scope
    const path_scope = if (path_arg) |p| try paths.normalize_path_scope(allocator, p, sess.project_root) else null;
    defer if (path_scope) |ps| allocator.free(ps);

    // Resolve file
    const resolved_files = try queries.resolve_file(allocator, sess.db, file_arg.?, path_scope);
    defer {
        for (resolved_files) |f| allocator.free(f);
        allocator.free(resolved_files);
    }

    if (resolved_files.len == 0) {
        std.debug.print("Error: File '{s}' not found\n", .{file_arg.?});
        std.process.exit(1);
    }

    const file_path = resolved_files[0];

    // Get symbols in file
    const syms = try queries.get_file_symbols(allocator, sess.db, file_path, null);
    defer {
        for (syms) |s| {
            allocator.free(s.symbol);
            allocator.free(s.display_name);
        }
        allocator.free(syms);
    }

    if (syms.len == 0) {
        std.debug.print("No symbols found in '{s}'\n", .{file_path});
        std.process.exit(1);
    }

    // Get symbol IDs
    var symbol_ids: std.ArrayList(i64) = .empty;
    defer symbol_ids.deinit(allocator);

    for (syms) |sym| {
        try symbol_ids.append(allocator, sym.id);
    }

    // Get importers
    const importers = try queries.get_importer_paths(allocator, sess.db, symbol_ids.items, file_path, limit + 1);
    defer {
        for (importers) |imp| allocator.free(imp);
        allocator.free(importers);
    }

    // Filter by path scope
    var filtered_importers: std.ArrayList([]const u8) = .empty;
    defer filtered_importers.deinit(allocator);

    for (importers) |imp| {
        if (paths.path_in_scope(imp, path_scope)) {
            try filtered_importers.append(allocator, imp);
        }
    }

    if (filtered_importers.items.len == 0) {
        std.debug.print("No reverse dependencies found for '{s}'\n", .{file_path});
        std.process.exit(1);
    }

    // Sort and limit
    std.mem.sort([]const u8, filtered_importers.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);

    const trimmed = if (filtered_importers.items.len > limit) filtered_importers.items[0..limit] else filtered_importers.items;

    for (trimmed) |dep| {
        output.print(io, "{s}\n", .{dep});
    }
}
