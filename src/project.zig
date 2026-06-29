const std = @import("std");
const c = @import("c");

pub const Language = enum {
    typescript,
    python,
};

fn getcwd_alloc(allocator: std.mem.Allocator) ![]u8 {
    var buf: [c.PATH_MAX]u8 = undefined;
    if (c.getcwd(&buf, buf.len)) |_| {
        const len = std.mem.indexOfScalar(u8, &buf, 0) orelse buf.len;
        return allocator.dupe(u8, buf[0..len]);
    } else {
        return error.GetCurrentDirectoryFailed;
    }
}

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

fn file_exists(path: []const u8) bool {
    const path_z = std.heap.c_allocator.allocSentinel(u8, path.len, 0) catch return false;
    @memcpy(path_z[0..path.len], path);
    defer std.heap.c_allocator.free(path_z);
    return c.access(path_z.ptr, c.F_OK) == 0;
}

pub fn find_project_root_and_language(allocator: std.mem.Allocator, start_dir: ?[]const u8) !struct { root: ?[]const u8, lang: ?Language } {
    const start = start_dir orelse try getcwd_alloc(allocator);
    defer if (start_dir == null) allocator.free(start);

    var current = try realpath_alloc(allocator, start);

    while (true) {
        if (check_markers(current)) |lang| {
            return .{ .root = current, .lang = lang };
        }

        const parent = std.fs.path.dirname(current);
        if (parent == null or std.mem.eql(u8, parent.?, current)) {
            allocator.free(current);
            return .{ .root = null, .lang = null };
        }
        allocator.free(current);
        current = try allocator.dupe(u8, parent.?);
    }
}

pub fn find_project_root(allocator: std.mem.Allocator, start_dir: ?[]const u8) !?[]const u8 {
    const result = try find_project_root_and_language(allocator, start_dir);
    return result.root;
}

pub fn detect_language(allocator: std.mem.Allocator, project_root: []const u8) !?Language {
    const result = try find_project_root_and_language(allocator, project_root);
    return result.lang;
}

fn check_markers(dir: []const u8) ?Language {
    const ts_markers = [_][]const u8{ "package.json", "tsconfig.json" };
    for (ts_markers) |marker| {
        const path = std.fs.path.join(std.heap.c_allocator, &.{ dir, marker }) catch continue;
        defer std.heap.c_allocator.free(path);
        if (file_exists(path)) {
            return .typescript;
        }
    }

    const py_markers = [_][]const u8{ "pyproject.toml", "setup.py" };
    for (py_markers) |marker| {
        const path = std.fs.path.join(std.heap.c_allocator, &.{ dir, marker }) catch continue;
        defer std.heap.c_allocator.free(path);
        if (file_exists(path)) {
            return .python;
        }
    }

    return null;
}
