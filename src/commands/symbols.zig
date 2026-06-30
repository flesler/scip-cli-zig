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
    var freq: bool = false;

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
        } else if (std.mem.eql(u8, arg, "--freq")) {
            freq = true;
        } else {
            // Positional argument: file
            file_arg = args[i];
        }
        i += 1;
    }

    if (file_arg == null) {
        std.debug.print("Error: symbols requires a file path\n", .{});
        std.process.exit(1);
    }

    // Setup session
    var sess = try session.setup(allocator);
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

    // Get symbols
    const syms = try queries.get_file_symbols(allocator, sess.db, file_path, limit + 1);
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

    const trimmed = if (syms.len > limit) syms[0..limit] else syms;

    if (freq) {
        // Filter out module symbols first
        var filtered: std.ArrayList(queries.FileSymbolResult) = .empty;
        errdefer {
            for (filtered.items) |s| {
                allocator.free(s.symbol);
                allocator.free(s.display_name);
            }
            filtered.deinit(allocator);
        }

        for (trimmed) |sym| {
            if (!std.mem.endsWith(u8, sym.symbol, "/")) {
                try filtered.append(allocator, .{
                    .id = sym.id,
                    .symbol = try allocator.dupe(u8, sym.symbol),
                    .display_name = try allocator.dupe(u8, sym.display_name),
                    .start_line = sym.start_line,
                    .end_line = sym.end_line,
                });
            }
        }
        defer {
            for (filtered.items) |s| {
                allocator.free(s.symbol);
                allocator.free(s.display_name);
            }
            filtered.deinit(allocator);
        }

        // Extract leaf names and count frequencies
        var name_counts = std.StringHashMap(usize).init(allocator);
        defer name_counts.deinit();

        const SymbolEntry = struct {
            symbol_id: i64,
            symbol_str: []const u8,
            display_name: []const u8,
            start_line: ?i64,
            end_line: ?i64,
            short: []const u8,
            count: usize,
        };

        var symbol_data: std.ArrayList(SymbolEntry) = .empty;
        defer {
            for (symbol_data.items) |s| {
                allocator.free(s.short);
                allocator.free(s.symbol_str);
                allocator.free(s.display_name);
            }
            symbol_data.deinit(allocator);
        }

        for (filtered.items) |sym| {
            const short = symbols.extract_leaf_name(sym.symbol);

            // Get or put in the hashmap, tracking whether we found it
            const gop = try name_counts.getOrPut(short);
            if (gop.found_existing) {
                gop.value_ptr.* += 1;
                allocator.free(short);
            } else {
                gop.value_ptr.* = 1;
                // Hashmap now owns short, don't free it here
            }

            const count = gop.value_ptr.*;
            // For symbol_data, we need our own copy regardless
            const short_for_data = try allocator.dupe(u8, gop.key_ptr.*);

            try symbol_data.append(allocator, .{
                .symbol_id = sym.id,
                .symbol_str = try allocator.dupe(u8, sym.symbol),
                .display_name = try allocator.dupe(u8, sym.display_name),
                .start_line = sym.start_line,
                .end_line = sym.end_line,
                .short = short_for_data,
                .count = count,
            });
        }

        // Sort by frequency (descending), then by name (ascending) for ties
        const Comparator = struct {
            fn lessThan(ctx: void, a: SymbolEntry, b: SymbolEntry) bool {
                _ = ctx;
                if (a.count != b.count) {
                    return a.count > b.count;
                }
                return std.mem.order(u8, a.short, b.short).compare(std.math.CompareOperator.lt);
            }
        };
        std.sort.block(SymbolEntry, symbol_data.items, {}, Comparator.lessThan);

        // Output sorted symbols
        for (symbol_data.items) |item| {
            const kind = symbols.infer_kind(item.symbol_str);
            const kind_str = @tagName(kind);

            const line_range = try output.format_line_range(allocator, if (item.start_line) |l| @as(usize, @intCast(l)) else null, if (item.end_line) |l| @as(usize, @intCast(l)) else null, "-");
            defer allocator.free(line_range);

            output.print(io, "{s} {s} {s}\n", .{ line_range, kind_str, item.short });
        }
    } else {
        // Original behavior
        for (trimmed) |sym| {
            // Skip module symbols (same as Python)
            if (std.mem.endsWith(u8, sym.symbol, "/")) {
                continue;
            }

            const kind = symbols.infer_kind(sym.symbol);
            const kind_str = @tagName(kind);

            const name = symbols.extract_leaf_name(sym.symbol);

            const line_range = try output.format_line_range(allocator, if (sym.start_line) |l| @as(usize, @intCast(l)) else null, if (sym.end_line) |l| @as(usize, @intCast(l)) else null, "-");
            defer allocator.free(line_range);

            output.print(io, "{s} {s} {s}\n", .{ line_range, kind_str, name });
        }
    }
}
