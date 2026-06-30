const std = @import("std");
const sql = @import("sql.zig");
const c = @import("c");

fn realpath_alloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(path_z[0..path.len], path);
    defer allocator.free(path_z);
    var buf: [c.PATH_MAX]u8 = undefined;
    if (c.realpath(path_z.ptr, &buf)) |_| {
        const len = std.mem.indexOfScalar(u8, &buf, 0) orelse buf.len;
        return allocator.dupe(u8, buf[0..len]);
    } else {
        return error.RealPathFailed;
    }
}

pub fn normalize_path_scope(allocator: std.mem.Allocator, path_arg: ?[]const u8, project_root: []const u8) !?[]const u8 {
    if (path_arg == null or path_arg.?.len == 0) {
        return null;
    }

    const path = path_arg.?;

    // Resolve project_root to absolute
    const root_real = try realpath_alloc(allocator, project_root);
    defer allocator.free(root_real);

    // Resolve candidate path
    const candidate_real: []const u8 = blk: {
        if (std.fs.path.isAbsolute(path)) {
            break :blk try realpath_alloc(allocator, path);
        } else {
            const joined = try std.fs.path.join(allocator, &.{ root_real, path });
            defer allocator.free(joined);
            break :blk try realpath_alloc(allocator, joined);
        }
    };
    defer allocator.free(candidate_real);

    // Check if candidate is under root
    if (!std.mem.startsWith(u8, candidate_real, root_real)) {
        return error.PathEscapesProjectRoot;
    }

    // Get relative path
    const relative = candidate_real[root_real.len..];
    const relative_trimmed = if (relative.len > 0 and relative[0] == std.fs.path.sep) relative[1..] else relative;

    if (relative_trimmed.len == 0) {
        return try allocator.dupe(u8, ".");
    }

    // Convert to POSIX-style (forward slashes)
    const result = try allocator.dupe(u8, relative_trimmed);
    for (result) |*ch| {
        if (ch.* == std.fs.path.sep) {
            ch.* = '/';
        }
    }
    return result;
}

pub fn path_in_scope(relative_path: []const u8, scope: ?[]const u8) bool {
    if (scope == null or scope.?.len == 0) {
        return true;
    }

    const s = scope.?;

    // Exact match
    if (std.mem.eql(u8, relative_path, s)) {
        return true;
    }

    // Check if relative_path starts with scope/
    const scope_trimmed = if (s.len > 0 and s[s.len - 1] == '/') s[0 .. s.len - 1] else s;
    const prefix = std.fmt.allocPrint(std.heap.c_allocator, "{s}/", .{scope_trimmed}) catch return false;
    defer std.heap.c_allocator.free(prefix);

    return std.mem.startsWith(u8, relative_path, prefix);
}

pub const PathFilterResult = struct {
    clause: []const u8,
    params: []const []const u8,

    pub fn deinit(self: *PathFilterResult, allocator: std.mem.Allocator) void {
        allocator.free(self.clause);
        for (self.params) |p| {
            allocator.free(p);
        }
        allocator.free(self.params);
    }
};

pub fn path_filter_sql(allocator: std.mem.Allocator, db: *sql.Db, scope: ?[]const u8, doc_alias: []const u8) !PathFilterResult {
    if (scope == null or scope.?.len == 0) {
        return PathFilterResult{
            .clause = try allocator.dupe(u8, ""),
            .params = &.{},
        };
    }

    const s = scope.?;
    const col = try std.fmt.allocPrint(allocator, "{s}.relative_path", .{doc_alias});
    defer allocator.free(col);

    // Check if scope is a file
    const check_sql = try std.fmt.allocPrint(allocator, "SELECT 1 FROM documents WHERE relative_path = '{s}' LIMIT 1", .{s});
    defer allocator.free(check_sql);

    const is_file = db.query_single(allocator, check_sql) catch null;

    if (is_file != null) {
        const clause = try std.fmt.allocPrint(allocator, " AND {s} = ?", .{col});
        const params = try allocator.alloc([]const u8, 1);
        params[0] = try allocator.dupe(u8, s);
        return PathFilterResult{ .clause = clause, .params = params };
    }

    // Directory scope
    const scope_trimmed = if (s.len > 0 and s[s.len - 1] == '/') s[0 .. s.len - 1] else s;
    const escaped = try sql.escape_like(allocator, scope_trimmed);
    defer allocator.free(escaped);

    const like_pattern = try std.fmt.allocPrint(allocator, "{s}/%", .{escaped});
    defer allocator.free(like_pattern);

    const clause = try std.fmt.allocPrint(allocator, " AND ({s} = ? OR {s} LIKE ? ESCAPE '\\')", .{ col, col });
    const params = try allocator.alloc([]const u8, 2);
    params[0] = try allocator.dupe(u8, s);
    params[1] = try allocator.dupe(u8, like_pattern);

    return PathFilterResult{ .clause = clause, .params = params };
}

pub fn path_filter_sql_any(allocator: std.mem.Allocator, db: *sql.Db, scope: ?[]const u8, doc_aliases: []const []const u8) !PathFilterResult {
    if (scope == null or scope.?.len == 0) {
        return PathFilterResult{
            .clause = try allocator.dupe(u8, ""),
            .params = &.{},
        };
    }

    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    var params: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (params.items) |p| allocator.free(p);
        params.deinit(allocator);
    }

    for (doc_aliases) |alias| {
        var filter = try path_filter_sql(allocator, db, scope, alias);
        defer filter.deinit(allocator);
        if (filter.clause.len == 0) continue;
        const trimmed = if (std.mem.startsWith(u8, filter.clause, " AND "))
            filter.clause[5..]
        else
            filter.clause;
        try parts.append(allocator, try allocator.dupe(u8, trimmed));
        for (filter.params) |param| {
            try params.append(allocator, try allocator.dupe(u8, param));
        }
    }

    if (parts.items.len == 0) {
        return PathFilterResult{ .clause = try allocator.dupe(u8, ""), .params = &.{} };
    }

    const clause = if (parts.items.len == 1)
        try std.fmt.allocPrint(allocator, " AND {s}", .{parts.items[0]})
    else
        try std.fmt.allocPrint(allocator, " AND ({s})", .{try std.mem.join(allocator, " OR ", parts.items)});
    return PathFilterResult{
        .clause = clause,
        .params = try params.toOwnedSlice(allocator),
    };
}

pub fn list_indexed_paths_in_scope(allocator: std.mem.Allocator, db: *sql.Db, scope: []const u8) ![][]const u8 {
    var filter = try path_filter_sql(allocator, db, scope, "d");
    defer filter.deinit(allocator);

    if (filter.clause.len == 0) {
        return &.{};
    }

    const query = try std.fmt.allocPrint(allocator, "SELECT d.relative_path FROM documents d WHERE 1=1{s} ORDER BY d.relative_path", .{filter.clause});
    defer allocator.free(query);

    const rows = try db.query_strings(allocator, query, filter.params);
    return rows;
}

test "path_in_scope" {
    try std.testing.expect(path_in_scope("src/main.zig", null));
    try std.testing.expect(path_in_scope("src/main.zig", "src/main.zig"));
    try std.testing.expect(path_in_scope("src/main.zig", "src"));
    try std.testing.expect(path_in_scope("src/sub/file.zig", "src"));
    try std.testing.expect(!path_in_scope("other/file.zig", "src"));
}
