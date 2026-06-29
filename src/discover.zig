const std = @import("std");
const c = @import("c");
const cache = @import("cache.zig");

pub const SKIP_DIR_NAMES = [_][]const u8{
    "node_modules",
    ".git",
    "dist",
    "build",
    ".next",
    "coverage",
    ".cache",
    "vendor",
    ".turbo",
    ".nx",
    "tmp",
};

fn read_json(allocator: std.mem.Allocator, path: []const u8) ?std.json.Parsed(std.json.Value) {
    const path_z = allocator.allocSentinel(u8, path.len, 0) catch return null;
    defer allocator.free(path_z);
    @memcpy(path_z[0..path.len], path);

    const file = c.fopen(path_z.ptr, "r") orelse return null;
    defer _ = c.fclose(file);

    _ = c.fseek(file, 0, c.SEEK_END);
    const size = c.ftell(file);
    _ = c.fseek(file, 0, c.SEEK_SET);

    const content = allocator.alloc(u8, @as(usize, @intCast(size))) catch return null;
    defer allocator.free(content);

    const bytes_read = c.fread(content.ptr, 1, @as(usize, @intCast(size)), file);
    if (bytes_read != @as(usize, @intCast(size))) return null;

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch return null;
    return parsed;
}

fn tsconfig_project_root(allocator: std.mem.Allocator, path: []const u8) bool {
    const parsed = read_json(allocator, path) orelse return false;
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };

    const basename = std.fs.path.basename(path);
    
    if (std.mem.startsWith(u8, basename, "tsconfig.") and 
        !std.mem.eql(u8, basename, "tsconfig.json")) {
        if (!obj.contains("include") and !obj.contains("files") and !obj.contains("references")) {
            return false;
        }
    }

    return obj.contains("include") or obj.contains("files") or obj.contains("references") or 
           std.mem.eql(u8, basename, "tsconfig.json");
}

fn tsconfig_covers_subdirectories(allocator: std.mem.Allocator, tsconfig_path: []const u8) bool {
    const parsed = read_json(allocator, tsconfig_path) orelse return false;
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };

    const include = obj.get("include") orelse return false;
    const arr = switch (include) {
        .array => |a| a,
        else => return false,
    };

    if (arr.items.len == 0) return false;

    for (arr.items) |item| {
        if (item == .string) {
            const pattern = item.string;
            if (std.mem.indexOf(u8, pattern, "**") != null or std.mem.indexOf(u8, pattern, "/") != null) {
                return true;
            }
        }
    }

    return false;
}

fn should_skip_dir(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, ".")) return true;
    for (SKIP_DIR_NAMES) |skip| {
        if (std.mem.eql(u8, name, skip)) return true;
    }
    return false;
}

pub fn walk_tsconfig_projects(allocator: std.mem.Allocator, root: []const u8) ![][]const u8 {
    var projects: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (projects.items) |p| allocator.free(p);
        projects.deinit(allocator);
    }

    // Use find command to locate tsconfig files
    const cmd = try std.fmt.allocPrint(allocator, "find {s} -name 'tsconfig*.json' -type f 2>/dev/null", .{root});
    defer allocator.free(cmd);

    const cmd_z = try allocator.allocSentinel(u8, cmd.len, 0);
    @memcpy(cmd_z[0..cmd.len], cmd);
    defer allocator.free(cmd_z);

    const file = c.popen(cmd_z.ptr, "r") orelse return projects.toOwnedSlice(allocator);
    defer _ = c.pclose(file);

    var buf: [4096]u8 = undefined;
    while (c.fgets(&buf, buf.len, file)) |line_ptr| {
        const line = std.mem.span(line_ptr);
        const trimmed = std.mem.trim(u8, line, " \n\r");
        if (trimmed.len == 0) continue;

        if (!tsconfig_project_root(allocator, trimmed)) continue;

        const project_dir = std.fs.path.dirname(trimmed) orelse continue;
        const resolved = cache.realpath_alloc(allocator, project_dir) catch continue;

        if (!std.mem.startsWith(u8, resolved, root)) {
            allocator.free(resolved);
            continue;
        }

        try projects.append(allocator, resolved);
    }

    return projects.toOwnedSlice(allocator);
}

fn dedupe_nested(allocator: std.mem.Allocator, projects: [][]const u8) ![][]const u8 {
    if (projects.len <= 1) return projects;

    var kept: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (kept.items) |p| allocator.free(p);
        kept.deinit(allocator);
    }

    for (projects) |candidate| {
        var is_ancestor = false;
        for (projects) |other| {
            if (!std.mem.eql(u8, other, candidate) and std.mem.startsWith(u8, candidate, other)) {
                is_ancestor = true;
                break;
            }
        }
        if (!is_ancestor) {
            try kept.append(allocator, try allocator.dupe(u8, candidate));
        }
    }

    for (projects) |p| allocator.free(p);
    allocator.free(projects);

    return kept.toOwnedSlice(allocator);
}

pub fn discover_typescript_projects(allocator: std.mem.Allocator, root: []const u8) ![][]const u8 {
    const resolved_root = cache.realpath_alloc(allocator, root) catch return try allocator.alloc([]const u8, 1);
    defer allocator.free(resolved_root);

    const discovered = walk_tsconfig_projects(allocator, resolved_root) catch return try allocator.alloc([]const u8, 1);
    const deduped = try dedupe_nested(allocator, discovered);
    
    if (deduped.len == 0) {
        var result = try allocator.alloc([]const u8, 1);
        result[0] = try allocator.dupe(u8, ".");
        return result;
    }

    return deduped;
}

pub fn should_index_root_alongside_projects(allocator: std.mem.Allocator, root: []const u8, projects: [][]const u8) bool {
    if (projects.len == 0) return false;
    if (projects.len == 1 and std.mem.eql(u8, projects[0], ".")) return false;

    const root_tsconfig = std.fs.path.join(allocator, &.{ root, "tsconfig.json" }) catch return false;
    defer allocator.free(root_tsconfig);

    const path_z = allocator.allocSentinel(u8, root_tsconfig.len, 0) catch return false;
    defer allocator.free(path_z);
    @memcpy(path_z[0..root_tsconfig.len], root_tsconfig);

    if (c.access(path_z.ptr, c.F_OK) != 0) {
        return false;
    }

    return tsconfig_covers_subdirectories(allocator, root_tsconfig);
}

test "should_skip_dir" {
    try std.testing.expect(should_skip_dir("node_modules"));
    try std.testing.expect(should_skip_dir(".git"));
    try std.testing.expect(should_skip_dir(".hidden"));
    try std.testing.expect(!should_skip_dir("src"));
    try std.testing.expect(!should_skip_dir("lib"));
}
