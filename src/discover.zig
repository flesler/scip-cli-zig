const std = @import("std");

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

fn read_json(allocator: std.mem.Allocator, path: []const u8) ?std.json.Value {
    const file = std.fs.cwd().openFile(path, .{}) catch return null;
    defer file.close();

    const content = file.readToEndAlloc(allocator, 10 * 1024 * 1024) catch return null;
    defer allocator.free(content);

    return std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch return null;
}

fn tsconfig_project_root(allocator: std.mem.Allocator, path: []const u8) bool {
    const data = read_json(allocator, path) orelse return false;
    defer data.deinit(allocator);

    const obj = switch (data.value) {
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
    const data = read_json(allocator, tsconfig_path) orelse return false;
    defer data.deinit(allocator);

    const obj = switch (data.value) {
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

    var dir = std.fs.cwd().openDir(root, .{ .iterate = true }) catch return projects.toOwnedSlice();
    defer dir.close();

    var walker = dir.walk(allocator) catch return projects.toOwnedSlice();
    defer walker.deinit(allocator);

    while (walker.next() catch null) |entry| {
        if (entry.kind != .file) continue;
        
        const basename = std.fs.path.basename(entry.path);
        if (!std.mem.startsWith(u8, basename, "tsconfig") or !std.mem.endsWith(u8, basename, ".json")) {
            continue;
        }

        const full_path = std.fs.path.join(allocator, &.{ root, entry.path }) catch continue;
        defer allocator.free(full_path);

        if (!tsconfig_project_root(allocator, full_path)) continue;

        const project_dir = std.fs.path.dirname(full_path) orelse continue;
        const resolved = std.fs.cwd().realpathAlloc(allocator, project_dir) catch continue;
        
        if (!std.mem.startsWith(u8, resolved, root)) {
            allocator.free(resolved);
            continue;
        }

        try projects.append(allocator, resolved);
    }

    return projects.toOwnedSlice();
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

    return kept.toOwnedSlice();
}

pub fn discover_typescript_projects(allocator: std.mem.Allocator, root: []const u8) ![][]const u8 {
    const resolved_root = std.fs.cwd().realpathAlloc(allocator, root) catch return try allocator.alloc([]const u8, 1);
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

    if (!std.fs.cwd().access(root_tsconfig, .{})) {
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
