const std = @import("std");
const c = @import("c");
const sql = @import("sql.zig");
const symbols = @import("symbols.zig");

pub const DEFAULT_MAX_DEF_LINES: usize = 80;
pub const DEFAULT_MAX_DEF_CHARS: usize = 32_000;

pub fn print(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    const stdout = std.Io.File.stdout();
    const formatted = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch return;
    defer std.heap.page_allocator.free(formatted);
    std.Io.File.writeStreamingAll(stdout, io, formatted) catch {};
}

pub fn ambiguous_label(allocator: std.mem.Allocator, sym_str: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, sym_str, "scip-")) {
        const leaf = symbols.extract_leaf_name(sym_str);

        const rel_path = symbols.extract_file_path_from_symbol(sym_str);
        if (rel_path) |path| {
            return std.fmt.allocPrint(allocator, "{s} ({s})", .{ leaf, path });
        }
        return allocator.dupe(u8, leaf);
    }
    return allocator.dupe(u8, sym_str);
}

pub fn symbol_output_label(allocator: std.mem.Allocator, query_name: []const u8, symbol_str: []const u8, matches_for_query: usize) ![]const u8 {
    if (matches_for_query > 1) {
        return ambiguous_label(allocator, symbol_str);
    }
    return allocator.dupe(u8, query_name);
}

pub fn maybe_print_symbol_header(io: std.Io, label: []const u8, show_header: bool) void {
    if (show_header) {
        print(io, "{s}\n", .{label});
    }
}

pub fn warn_ambiguous(name: []const u8, matches_len: usize, context: []const u8) void {
    if (matches_len <= 1) return;
    std.debug.print("Ambiguous {s} '{s}' ({d} matches). Using first match.\n", .{ context, name, matches_len });
}

pub fn warn_ambiguous_refs(allocator: std.mem.Allocator, db: *sql.Db, name: []const u8, matches: []const @import("queries.zig").SymbolResult) !void {
    if (matches.len <= 1) return;
    const queries = @import("queries.zig");

    var parts: std.ArrayList([]const u8) = .empty;
    defer {
        for (parts.items) |p| allocator.free(p);
        parts.deinit(allocator);
    }

    for (matches) |sym| {
        const label = try ambiguous_label(allocator, sym.symbol);
        defer allocator.free(label);
        const count = try queries.symbol_external_ref_count(db, sym.id);
        const part = try std.fmt.allocPrint(allocator, "{s} ext_refs={d}", .{ label, count });
        try parts.append(allocator, part);
    }

    const joined = try std.mem.join(allocator, "; ", parts.items);
    defer allocator.free(joined);

    std.debug.print("Ambiguous symbol '{s}' ({d} matches). Use --path to narrow. {s}\n", .{ name, matches.len, joined });
}

pub fn format_line_range(allocator: std.mem.Allocator, start_line: ?usize, end_line: ?usize, sep: []const u8) ![]const u8 {
    if (start_line != null and end_line != null) {
        return std.fmt.allocPrint(allocator, "{d}{s}{d}", .{ start_line.? + 1, sep, end_line.? + 1 });
    }
    if (start_line != null) {
        return std.fmt.allocPrint(allocator, "{d}{s}?", .{ start_line.? + 1, sep });
    }
    return allocator.dupe(u8, "??");
}

pub fn limit_and_warn(items_len: usize, limit: usize, label: []const u8) usize {
    if (items_len > limit) {
        std.debug.print("# Warning: more than {d} {s}, showing first {d}\n", .{ limit, label, limit });
        return limit;
    }
    return items_len;
}

pub fn resolve_max_def_lines(cli_value: ?usize) !usize {
    if (cli_value != null) {
        return cli_value.?;
    }

    const getenv_result = c.getenv("SCIP_CLI_MAX_DEF_LINES");
    if (getenv_result) |env_ptr| {
        const env = std.mem.span(env_ptr);
        return std.fmt.parseInt(usize, env, 10) catch {
            return error.InvalidMaxDefLines;
        };
    }

    return DEFAULT_MAX_DEF_LINES;
}

pub fn format_def_body(allocator: std.mem.Allocator, lines: ?[]const []const u8, start_line: usize, end_line: usize, max_lines: ?usize, max_chars: ?usize, offset: usize, line_numbers: bool) !struct { body: []const u8, truncated: bool, start_line: usize, end_line: usize } {
    if (lines == null) {
        return .{ .body = try allocator.dupe(u8, "(could not read source)"), .truncated = false, .start_line = start_line, .end_line = end_line };
    }

    const ml = max_lines orelse DEFAULT_MAX_DEF_LINES;
    const mc = max_chars orelse DEFAULT_MAX_DEF_CHARS;

    if (ml == 0 and mc == 0) {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(allocator);
        for (lines.?, 0..) |line, idx| {
            try body.appendSlice(allocator, line);
            if (idx + 1 < lines.?.len) {
                try body.append(allocator, '\n');
            }
        }
        if (line_numbers) {
            const numbered = try add_line_numbers(allocator, body.items, start_line);
            return .{ .body = numbered, .truncated = false, .start_line = start_line, .end_line = end_line };
        }
        return .{ .body = try allocator.dupe(u8, body.items), .truncated = false, .start_line = start_line, .end_line = end_line };
    }

    var selected: std.ArrayList([]const u8) = .empty;
    defer selected.deinit(allocator);

    var current_start = start_line;

    if (offset > 0 and offset < lines.?.len) {
        for (lines.?[offset..]) |line| {
            try selected.append(allocator, line);
        }
        current_start += offset;
    } else {
        for (lines.?) |line| {
            try selected.append(allocator, line);
        }
    }

    var truncated = false;

    if (ml > 0 and selected.items.len > ml) {
        selected.shrinkRetainingCapacity(ml);
        truncated = true;
    }

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);

    for (selected.items, 0..) |line, idx| {
        try body.appendSlice(allocator, line);
        if (idx < selected.items.len - 1) {
            try body.appendSlice(allocator, "\n");
        }
    }

    if (mc > 0 and body.items.len > mc) {
        body.shrinkRetainingCapacity(mc);
        try body.appendSlice(allocator, "\n...");
        truncated = true;
    }

    if (line_numbers) {
        const numbered = try add_line_numbers(allocator, body.items, current_start);
        const shown_end = if (selected.items.len > 0) current_start + selected.items.len - 1 else current_start;
        return .{ .body = numbered, .truncated = truncated, .start_line = current_start, .end_line = shown_end };
    }

    const shown_end = if (selected.items.len > 0) current_start + selected.items.len - 1 else current_start;
    return .{ .body = try allocator.dupe(u8, body.items), .truncated = truncated, .start_line = current_start, .end_line = shown_end };
}

fn add_line_numbers(allocator: std.mem.Allocator, body: []const u8, start_line: usize) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    var lines = std.mem.splitScalar(u8, body, '\n');
    var i: usize = 0;
    while (lines.next()) |line| : (i += 1) {
        const line_num = start_line + i + 1;
        const formatted = try std.fmt.allocPrint(allocator, "{d}|{s}\n", .{ line_num, line });
        defer allocator.free(formatted);
        try result.appendSlice(allocator, formatted);
    }

    return result.toOwnedSlice(allocator);
}

pub fn print_def_truncation_notice(io: std.Io, query_name: []const u8, body_offset: usize, lines_shown: usize, def_body_lines: usize) void {
    const next_offset = body_offset + lines_shown;
    if (next_offset >= def_body_lines) return;

    const at_line = body_offset + lines_shown;
    print(io, "Warning: truncated at line {d}/{d} of definition. Continue: code --offset {d} {s}\n", .{ at_line, def_body_lines, next_offset, query_name });
}
