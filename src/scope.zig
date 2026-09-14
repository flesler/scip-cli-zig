const std = @import("std");
const metadata = @import("metadata.zig");

pub const IndexScope = struct {
    paths: []const []const u8,

    pub fn deinit(self: *IndexScope, allocator: std.mem.Allocator) void {
        for (self.paths) |path| {
            allocator.free(path);
        }
        allocator.free(self.paths);
    }
};

pub fn load_index_scope(allocator: std.mem.Allocator, project_root: []const u8) !?IndexScope {
    var loaded = try metadata.load_metadata(allocator, project_root);
    defer loaded.deinit(allocator);

    if (loaded.scope_paths == null or loaded.scope_paths.?.len == 0) {
        return null;
    }

    const paths = try allocator.alloc([]const u8, loaded.scope_paths.?.len);
    for (loaded.scope_paths.?, 0..) |path, i| {
        paths[i] = try allocator.dupe(u8, path);
    }

    return IndexScope{ .paths = paths };
}

pub fn save_index_scope(allocator: std.mem.Allocator, project_root: []const u8, paths: ?[]const []const u8) !void {
    var current = try metadata.load_metadata(allocator, project_root);
    defer current.deinit(allocator);

    const scope_paths: ?[]const []const u8 = if (paths != null and paths.?.len > 0) paths else null;

    try metadata.save_metadata(allocator, project_root, .{
        .scope_paths = scope_paths,
        .exclude_globs = current.exclude_globs,
    });
    current.scope_paths = null;
    current.exclude_globs = null;
}

pub fn project_in_scope(project: []const u8, scope_paths: []const []const u8) bool {
    for (scope_paths) |prefix| {
        const p = std.mem.trim(u8, prefix, "/");
        if (std.mem.eql(u8, project, p) or std.mem.startsWith(u8, project, p) and project.len > p.len and project[p.len] == '/') {
            return true;
        }
    }
    return false;
}

pub fn projects_matching_scope(allocator: std.mem.Allocator, projects: []const []const u8, scope_paths: []const []const u8) ![][]const u8 {
    var result: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (result.items) |p| allocator.free(p);
        result.deinit(allocator);
    }

    for (projects) |proj| {
        if (project_in_scope(proj, scope_paths)) {
            try result.append(allocator, try allocator.dupe(u8, proj));
        }
    }

    return result.toOwnedSlice(allocator);
}

test "project_in_scope" {
    const scope_paths = [_][]const u8{ "src/app", "lib" };
    try std.testing.expect(project_in_scope("src/app", &scope_paths));
    try std.testing.expect(project_in_scope("src/app/sub", &scope_paths));
    try std.testing.expect(project_in_scope("lib", &scope_paths));
    try std.testing.expect(project_in_scope("lib/foo", &scope_paths));
    try std.testing.expect(!project_in_scope("src", &scope_paths));
    try std.testing.expect(!project_in_scope("other", &scope_paths));
}
