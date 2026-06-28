const std = @import("std");

pub const Language = enum {
    typescript,
    python,
};

pub fn find_project_root_and_language(allocator: std.mem.Allocator, start_dir: ?[]const u8) !struct { root: ?[]const u8, lang: ?Language } {
    const start = start_dir orelse try std.process.getCwdAlloc(allocator);
    defer if (start_dir == null) allocator.free(start);

    var current = try std.fs.cwd().realpathAlloc(allocator, start);
    defer allocator.free(current);

    while (true) {
        if (check_markers(current)) |lang| {
            return .{ .root = current, .lang = lang };
        }

        const parent = std.fs.path.dirname(current);
        if (parent == null or std.mem.eql(u8, parent.?, current)) {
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
        const path = std.fs.path.join(std.heap.page_allocator, &.{ dir, marker }) catch continue;
        defer std.heap.page_allocator.free(path);
        if (std.fs.cwd().access(path, .{})) |_| {
            return .typescript;
        } else |_| {}
    }

    const py_markers = [_][]const u8{ "pyproject.toml", "setup.py" };
    for (py_markers) |marker| {
        const path = std.fs.path.join(std.heap.page_allocator, &.{ dir, marker }) catch continue;
        defer std.heap.page_allocator.free(path);
        if (std.fs.cwd().access(path, .{})) |_| {
            return .python;
        } else |_| {}
    }

    return null;
}
