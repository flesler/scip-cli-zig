const std = @import("std");
const sql = @import("../sql.zig");
const session = @import("../session.zig");
const queries = @import("../queries.zig");
const output = @import("../output.zig");
const paths = @import("../paths.zig");
const source = @import("../source.zig");

pub fn main(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    if (args.len == 0) {
        std.debug.print("Error: code requires at least one symbol name\n", .{});
        std.process.exit(1);
    }

    var sess = try session.setup(allocator);
    defer sess.deinit(allocator);

    var path_scope: ?[]const u8 = null;
    var limit: usize = 10;
    var max_lines: ?usize = null;
    var full = false;
    var offset: usize = 0;
    var snippet = false;
    var line_numbers = false;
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
        } else if (std.mem.eql(u8, arg, "--max-lines")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --max-lines requires a value\n", .{});
                std.process.exit(1);
            }
            max_lines = std.fmt.parseInt(usize, args[i], 10) catch {
                std.debug.print("Error: --max-lines must be a non-negative integer\n", .{});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--full")) {
            full = true;
        } else if (std.mem.eql(u8, arg, "--offset")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --offset requires a value\n", .{});
                std.process.exit(1);
            }
            offset = std.fmt.parseInt(usize, args[i], 10) catch {
                std.debug.print("Error: --offset must be a non-negative integer\n", .{});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--snippet")) {
            snippet = true;
        } else if (std.mem.eql(u8, arg, "--line-numbers") or std.mem.eql(u8, arg, "-n")) {
            line_numbers = true;
        } else {
            try symbol_names.append(allocator, try allocator.dupe(u8, arg));
        }
        i += 1;
    }
    defer {
        for (symbol_names.items) |s| allocator.free(s);
    }

    if (offset < 0) {
        std.debug.print("Error: --offset must be >= 0, got {d}\n", .{offset});
        std.process.exit(1);
    }

    // Resolve max lines
    const max_def_lines = if (snippet) @as(?usize, 1) else if (full) @as(?usize, 0) else try output.resolve_max_def_lines(max_lines);
    const max_def_chars = if (max_def_lines == 0) @as(?usize, 0) else null;

    // Resolve symbols
    const SymbolGroup = struct { query_name: []const u8, symbols: []const queries.SymbolResult };
    var groups: std.ArrayList(SymbolGroup) = .empty;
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
        try groups.append(allocator, .{ .query_name = query_name, .symbols = trimmed });
    }

    const total = blk: {
        var sum: usize = 0;
        for (groups.items) |g| sum += g.symbols.len;
        break :blk sum;
    };

    if (total == 0) {
        std.process.exit(1);
    }

    const show_headers = total > 1;
    var printed: usize = 0;

    for (groups.items) |group| {
        for (group.symbols) |sym| {
            const loc = try source.resolve_def_location(allocator, sess.db, sess.project_root, sym.id, sym.symbol);
            if (loc == null) {
                std.debug.print("Warning: no definition location for '{s}'\n", .{group.query_name});
                continue;
            }

            const location = loc.?;
            defer allocator.free(location.relative_path);
            const def_body_lines = if (location.end_line != null and location.start_line != null) location.end_line.? - location.start_line.? + 1 else 0;
            const label = try output.symbol_output_label(allocator, group.query_name, sym.symbol, group.symbols.len);
            defer allocator.free(label);

            output.maybe_print_symbol_header(io, label, show_headers);

            if (snippet) {
                const start_usize: ?usize = if (location.start_line) |sl| @intCast(sl) else null;
                const end_usize: ?usize = if (location.end_line) |el| @intCast(el) else null;
                const lines = try source.read_source_lines(allocator, sess.project_root, location.relative_path, start_usize, start_usize);
                if (lines == null) {
                    const line_range = try output.format_line_range(allocator, start_usize, end_usize, ":");
                    defer allocator.free(line_range);
                    output.print(io, "{s}:{s} [file not found]\n", .{ location.relative_path, line_range });
                    printed += 1;
                    continue;
                }
                const lines_owned = lines.?;
                defer {
                    for (lines_owned) |l| allocator.free(l);
                    allocator.free(lines_owned);
                }

                const first_line = if (lines_owned.len > 0) std.mem.trimEnd(u8, lines_owned[0], " \t\r\n") else "";
                const line_range = try output.format_line_range(allocator, start_usize, end_usize, ":");
                defer allocator.free(line_range);

                if (line_numbers) {
                    const start_line = if (start_usize) |sl| sl + 1 else 0;
                    output.print(io, "{s}:{s} {d}|{s}\n", .{ location.relative_path, line_range, start_line, first_line });
                } else {
                    output.print(io, "{s}:{s} {s}\n", .{ location.relative_path, line_range, first_line });
                }
                printed += 1;
                continue;
            }

            const start_usize: ?usize = if (location.start_line) |sl| @intCast(sl) else null;
            const end_usize: ?usize = if (location.end_line) |el| @intCast(el) else null;
            const lines = try source.read_source_lines(allocator, sess.project_root, location.relative_path, start_usize, end_usize);
            defer if (lines) |l| {
                for (l) |line| allocator.free(line);
                allocator.free(l);
            };
            if (lines != null and offset >= lines.?.len) {
                std.debug.print("Warning: offset {d} is beyond definition\n", .{offset});
                const line_range = try output.format_line_range(allocator, start_usize, end_usize, ":");
                defer allocator.free(line_range);
                output.print(io, "{s}:{s}\n", .{ location.relative_path, line_range });
                printed += 1;
                continue;
            }

            const result = try output.format_def_body(allocator, lines, start_usize orelse 0, end_usize orelse 0, max_def_lines, max_def_chars, offset, line_numbers);
            defer allocator.free(result.body);

            const line_range = try output.format_line_range(allocator, start_usize, end_usize, ":");
            defer allocator.free(line_range);

            output.print(io, "{s}:{s}\n", .{ location.relative_path, line_range });
            output.print(io, "{s}\n", .{result.body});

            if (result.truncated) {
                const lines_shown = if (result.end_line >= result.start_line) result.end_line - result.start_line + 1 else 0;
                const line_limited = max_def_lines != null and max_def_lines.? > 0 and lines_shown >= max_def_lines.?;
                if (line_limited and offset + lines_shown < def_body_lines) {
                    output.print_def_truncation_notice(io, group.query_name, offset, lines_shown, @intCast(def_body_lines));
                }
            }
            printed += 1;
        }
    }

    if (printed == 0) {
        std.process.exit(1);
    }
}
