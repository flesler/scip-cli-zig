const std = @import("std");

pub const ProjectSettings = struct {
    max_heap_mb: ?u32 = null,
    index_roots: []const []const u8 = &.{},
    only_index_roots: bool = false,
};

pub const CONFIG_FILENAME = ".scip-cli.json";

pub fn load_project_config(allocator: std.mem.Allocator, project_root: []const u8) !ProjectSettings {
    const config_path = try std.fs.path.join(allocator, &.{ project_root, CONFIG_FILENAME });
    defer allocator.free(config_path);

    const file = std.fs.cwd().openFile(config_path, .{}) catch {
        return ProjectSettings{};
    };
    defer file.close();

    const content = file.readToEndAlloc(allocator, 1024 * 1024) catch {
        return ProjectSettings{};
    };
    defer allocator.free(content);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch {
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
        var roots = std.ArrayList([]const u8).init(allocator);
        errdefer roots.deinit();
        for (val.array.items) |item| {
            if (item != .string) return error.InvalidConfig;
            try roots.append(try allocator.dupe(u8, item.string));
        }
        settings.index_roots = try roots.toOwnedSlice();
    }

    if (obj.object.get("onlyIndexRoots")) |val| {
        if (val != .bool) return error.InvalidConfig;
        settings.only_index_roots = val.bool;
    }

    return settings;
}

pub fn resolve_index_roots(allocator: std.mem.Allocator, project_root: []const u8, settings: ProjectSettings) ![][]const u8 {
    var roots = std.ArrayList([]const u8).init(allocator);
    errdefer roots.deinit();

    const base = try std.fs.cwd().realpathAlloc(allocator, project_root);
    defer allocator.free(base);

    for (settings.index_roots) |entry| {
        const candidate = try std.fs.path.join(allocator, &.{ base, entry });
        defer allocator.free(candidate);

        const resolved = try std.fs.cwd().realpathAlloc(allocator, candidate);
        defer allocator.free(resolved);

        if (!std.mem.startsWith(u8, resolved, base)) {
            return error.IndexRootEscapesProject;
        }

        const stat = std.fs.cwd().statFile(resolved) catch {
            return error.IndexRootNotFound;
        };
        if (stat.kind != .directory) {
            return error.IndexRootNotFound;
        }

        const relative = try std.fs.path.relative(allocator, base, resolved);
        try roots.append(relative);
    }

    return roots.toOwnedSlice();
}
