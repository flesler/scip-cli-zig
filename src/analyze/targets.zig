const std = @import("std");
const sql = @import("../sql.zig");
const paths = @import("../paths.zig");
const queries = @import("../queries.zig");
const common = @import("common.zig");

pub const MAX_DIR_FILES: usize = 30;

pub const AnalyzeKind = enum {
    dir,
    file,
    symbol,
};

pub const AnalyzeTarget = struct {
    kind: AnalyzeKind,
    scope: ?[]const u8 = null,
    symbol_name: ?[]const u8 = null,
};

fn indexed_dir_scope(allocator: std.mem.Allocator, db: *sql.Db, target: []const u8) !?[]const u8 {
    var norm = try allocator.dupe(u8, std.mem.trim(u8, target, " \t"));
    defer allocator.free(norm);
    while (norm.len > 0 and (norm[norm.len - 1] == '/' or norm[norm.len - 1] == '\\')) {
        norm = norm[0 .. norm.len - 1];
    }
    if (norm.len == 0) return null;

    const exact_sql = "SELECT 1 FROM documents WHERE relative_path = ? LIMIT 1";
    var stmt = db.prepare(exact_sql) catch return null;
    defer stmt.deinit();
    stmt.bindText(1, norm) catch {};
    if (stmt.step() catch false) return null;

    const escaped = try sql.escape_like(allocator, norm);
    defer allocator.free(escaped);
    const like_pattern = try std.fmt.allocPrint(allocator, "{s}/%", .{escaped});
    defer allocator.free(like_pattern);

    const prefix_sql =
        \\SELECT relative_path FROM documents
        \\WHERE relative_path LIKE ? ESCAPE '\'
        \\ORDER BY relative_path
        \\LIMIT 1
    ;
    var stmt2 = db.prepare(prefix_sql) catch return null;
    defer stmt2.deinit();
    stmt2.bindText(1, like_pattern) catch {};
    if (stmt2.step() catch false) {
        return try allocator.dupe(u8, norm);
    }
    return null;
}

pub fn resolve_analyze_target(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    target: []const u8,
    project_root: []const u8,
    path_scope: ?[]const u8,
) !AnalyzeTarget {
    _ = project_root;
    const stripped = std.mem.trim(u8, target, " \t");
    if (stripped.len == 0) return error.EmptyTarget;

    if (try indexed_dir_scope(allocator, db, stripped)) |scope| {
        if (path_scope) |ps| {
            if (!paths.path_in_scope(scope, ps)) return error.TargetOutsidePathScope;
        }
        return .{ .kind = .dir, .scope = scope };
    }

    const files = try queries.resolve_file(allocator, db, stripped, path_scope);
    defer {
        for (files) |f| allocator.free(f);
        allocator.free(files);
    }
    if (files.len > 1) return error.AmbiguousFile;
    if (files.len == 1) {
        return .{ .kind = .file, .scope = try allocator.dupe(u8, files[0]) };
    }

    return .{ .kind = .symbol, .symbol_name = try allocator.dupe(u8, stripped) };
}

pub fn list_dir_files(allocator: std.mem.Allocator, db: *sql.Db, scope: []const u8, include_tests: bool) ![][]const u8 {
    const all = try paths.list_indexed_paths_in_scope(allocator, db, scope);
    errdefer {
        for (all) |p| allocator.free(p);
        allocator.free(all);
    }

    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }

    const scope_trim = std.mem.trimEnd(u8, scope, "/");
    for (all) |path| {
        if (std.mem.eql(u8, path, scope_trim)) continue;
        if (!include_tests and common.is_test_path(path)) continue;
        try out.append(allocator, try allocator.dupe(u8, path));
    }

    for (all) |p| allocator.free(p);
    allocator.free(all);
    return try out.toOwnedSlice(allocator);
}

pub const TargetError = error{
    EmptyTarget,
    AmbiguousFile,
    TargetOutsidePathScope,
};
