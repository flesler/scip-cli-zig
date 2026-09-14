const std = @import("std");
const c = @import("c");

pub const ProjectSettings = struct {
    max_heap_mb: ?u32 = null,
    index_roots: []const []const u8 = &.{},
    only_index_roots: bool = false,
    exclude_globs: []const []const u8 = &.{},
};

pub const CONFIG_FILENAME = ".scip-cli.json";

fn read_file_to_string(allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const path_z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(path_z[0..path.len], path);
    defer allocator.free(path_z);

    const file = c.fopen(path_z.ptr, "rb");
    if (file == null) return null;
    defer _ = c.fclose(file);

    _ = c.fseek(file, 0, c.SEEK_END);
    const size = c.ftell(file);
    if (size < 0) return null;
    _ = c.fseek(file, 0, c.SEEK_SET);

    const buf = try allocator.alloc(u8, @intCast(size));
    const read_size = c.fread(buf.ptr, 1, @intCast(size), file);
    if (read_size != @as(c_uint, @intCast(size))) {
        allocator.free(buf);
        return null;
    }

    return buf;
}

pub fn load_project_config(allocator: std.mem.Allocator, project_root: []const u8) !ProjectSettings {
    const config_path = try std.fs.path.join(allocator, &.{ project_root, CONFIG_FILENAME });
    defer allocator.free(config_path);

    const content = read_file_to_string(allocator, config_path) catch return ProjectSettings{};
    if (content == null) return ProjectSettings{};
    defer allocator.free(content.?);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content.?, .{}) catch {
        return error.InvalidConfig;
    };
    defer parsed.deinit();

    const obj = parsed.value;
    if (obj != .object) return error.InvalidConfig;

    var settings = ProjectSettings{};

    if (obj.object.get("maxHeapMb")) |val| {
        if (val != .integer) return error.InvalidConfig;
        if (val.integer <= 0) return error.InvalidConfig;
        settings.max_heap_mb = @intCast(val.integer);
    }

    if (obj.object.get("indexRoots")) |val| {
        if (val != .array) return error.InvalidConfig;
        var roots: std.ArrayList([]const u8) = .empty;
        errdefer roots.deinit(allocator);
        for (val.array.items) |item| {
            if (item != .string) return error.InvalidConfig;
            try roots.append(allocator, try allocator.dupe(u8, item.string));
        }
        settings.index_roots = try roots.toOwnedSlice(allocator);
    }

    if (obj.object.get("onlyIndexRoots")) |val| {
        if (val != .bool) return error.InvalidConfig;
        settings.only_index_roots = val.bool;
    }

    if (obj.object.get("excludeGlobs")) |val| {
        if (val != .array) return error.InvalidConfig;
        var globs: std.ArrayList([]const u8) = .empty;
        errdefer globs.deinit(allocator);
        for (val.array.items) |item| {
            if (item != .string) return error.InvalidConfig;
            try globs.append(allocator, try allocator.dupe(u8, item.string));
        }
        settings.exclude_globs = try globs.toOwnedSlice(allocator);
    }

    return settings;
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

fn is_directory(path: []const u8) bool {
    const path_z = std.heap.c_allocator.allocSentinel(u8, path.len, 0) catch return false;
    @memcpy(path_z[0..path.len], path);
    defer std.heap.c_allocator.free(path_z);

    var stat_buf: c.struct_stat = undefined;
    if (c.stat(path_z.ptr, &stat_buf) != 0) return false;
    return c.S_ISDIR(stat_buf.st_mode);
}

pub fn resolve_index_roots(allocator: std.mem.Allocator, project_root: []const u8, settings: ProjectSettings) ![][]const u8 {
    var roots: std.ArrayList([]const u8) = .empty;
    errdefer roots.deinit(allocator);

    const base = try realpath_alloc(allocator, project_root);
    defer allocator.free(base);

    for (settings.index_roots) |entry| {
        const candidate = try std.fs.path.join(allocator, &.{ base, entry });
        defer allocator.free(candidate);

        const resolved = try realpath_alloc(allocator, candidate);
        defer allocator.free(resolved);

        if (!std.mem.startsWith(u8, resolved, base)) {
            return error.IndexRootEscapesProject;
        }

        if (!is_directory(resolved)) {
            return error.IndexRootNotFound;
        }

        const relative = try std.fs.path.relative(allocator, "", null, base, resolved);
        try roots.append(allocator, relative);
    }

    return roots.toOwnedSlice(allocator);
}
