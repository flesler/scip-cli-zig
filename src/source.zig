const std = @import("std");
const c = @import("c");
const sql = @import("sql.zig");
const queries = @import("queries.zig");
const symbols = @import("symbols.zig");

pub const SourceError = error{
    FileNotFound,
    PermissionDenied,
    InvalidPath,
    ReadError,
};

pub fn read_source_lines(allocator: std.mem.Allocator, project_root: []const u8, relative_path: []const u8, start_line: ?usize, end_line: ?usize) !?[][]const u8 {
    const full_path = try resolve_source_path(allocator, project_root, relative_path) orelse return null;
    defer allocator.free(full_path);
    
    const content = try read_file_content(allocator, full_path) orelse return null;
    defer allocator.free(content);
    
    var lines: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (lines.items) |l| allocator.free(l);
        lines.deinit(allocator);
    }
    
    var iter = std.mem.splitScalar(u8, content, '\n');
    var line_idx: usize = 0;
    
    while (iter.next()) |line| {
        const should_include = if (start_line != null and end_line != null)
            line_idx >= start_line.? and line_idx <= end_line.?
        else
            true;
        
        if (should_include) {
            try lines.append(allocator, try allocator.dupe(u8, line));
        }
        line_idx += 1;
    }
    
    return if (lines.items.len > 0) try lines.toOwnedSlice(allocator) else null;
}

fn read_file_content(allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const path_z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(path_z[0..path.len], path);
    defer allocator.free(path_z);
    
    const file = c.fopen(path_z.ptr, "rb") orelse return null;
    defer _ = c.fclose(file);
    
    if (c.fseek(file, 0, c.SEEK_END) != 0) return null;
    const size = c.ftell(file);
    if (size < 0) return null;
    if (c.fseek(file, 0, c.SEEK_SET) != 0) return null;
    
    const usize_size: usize = @intCast(size);
    const buffer = try allocator.alloc(u8, usize_size);
    errdefer allocator.free(buffer);
    
    const read = c.fread(buffer.ptr, 1, usize_size, file);
    if (read != usize_size) {
        allocator.free(buffer);
        return null;
    }
    
    return buffer;
}

fn resolve_source_path(allocator: std.mem.Allocator, project_root: []const u8, relative_path: []const u8) !?[]const u8 {
    const full_path = std.fs.path.join(allocator, &.{ project_root, relative_path }) catch return null;
    
    const resolved = try realpath_alloc(allocator, full_path) orelse {
        allocator.free(full_path);
        return null;
    };
    defer allocator.free(resolved);
    
    const resolved_root = try realpath_alloc(allocator, project_root) orelse {
        allocator.free(full_path);
        return null;
    };
    defer allocator.free(resolved_root);
    
    if (!std.mem.startsWith(u8, resolved, resolved_root)) {
        allocator.free(full_path);
        return null;
    }
    
    return full_path;
}

fn realpath_alloc(allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const path_z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(path_z[0..path.len], path);
    defer allocator.free(path_z);
    
    var buf: [c.PATH_MAX]u8 = undefined;
    const result = c.realpath(path_z.ptr, &buf) orelse return null;
    const resolved = std.mem.span(result);
    return try allocator.dupe(u8, resolved);
}

fn fallback_def_location(allocator: std.mem.Allocator, db: *sql.Db, project_root: []const u8, symbol_str: []const u8) !?queries.DefLocation {
    const rel_path = try queries.resolve_document_path(allocator, db, symbol_str) orelse return null;
    defer allocator.free(rel_path);
    
    const leaf = symbols.extract_leaf_name(symbol_str);
    
    const lines = try read_source_lines(allocator, project_root, rel_path, null, null) orelse return null;
    defer {
        for (lines) |l| allocator.free(l);
        allocator.free(lines);
    }
    
    for (lines, 0..) |line, idx| {
        if (matches_def_pattern(line, leaf)) {
            return queries.DefLocation{ 
                .relative_path = try allocator.dupe(u8, rel_path), 
                .start_line = @intCast(idx), 
                .end_line = @intCast(idx),
            };
        }
    }
    
    return null;
}

fn matches_def_pattern(line: []const u8, leaf: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t");
    
    if (std.mem.indexOf(u8, trimmed, leaf)) |pos| {
        const after_leaf = trimmed[pos + leaf.len ..];
        if (after_leaf.len > 0) {
            const first_char = after_leaf[0];
            if (first_char == '(' or first_char == ':' or first_char == '<') {
                return true;
            }
        }
    }
    
    return false;
}

pub fn resolve_def_location(allocator: std.mem.Allocator, db: *sql.Db, project_root: []const u8, symbol_id: i64, symbol_str: []const u8) !?queries.DefLocation {
    if (try queries.get_def_location(allocator, db, symbol_id)) |loc| {
        return loc;
    }
    
    return try fallback_def_location(allocator, db, project_root, symbol_str);
}
