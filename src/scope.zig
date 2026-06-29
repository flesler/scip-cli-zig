const std = @import("std");
const c = @import("c");
const cache = @import("cache.zig");

pub const SCOPE_FILENAME = "index-scope.json";

pub const IndexScope = struct {
    paths: []const []const u8,

    pub fn deinit(self: *IndexScope, allocator: std.mem.Allocator) void {
        for (self.paths) |path| {
            allocator.free(path);
        }
        allocator.free(self.paths);
    }
};

fn scope_path(allocator: std.mem.Allocator, project_root: []const u8) ![]const u8 {
    const cache_dir = try cache.get_cache_dir(allocator, project_root);
    defer allocator.free(cache_dir);
    return std.fs.path.join(allocator, &.{ cache_dir, SCOPE_FILENAME });
}

fn c_path_z(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    const z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(z[0..path.len], path);
    return z;
}

fn read_file_content(allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const path_z = try c_path_z(allocator, path);
    defer allocator.free(path_z);

    const file = c.fopen(path_z.ptr, "rb") orelse return null;
    defer _ = c.fclose(file);

    _ = c.fseek(file, 0, c.SEEK_END);
    const size = c.ftell(file);
    _ = c.fseek(file, 0, c.SEEK_SET);

    const content = try allocator.alloc(u8, @as(usize, @intCast(size)));
    const bytes_read = c.fread(content.ptr, 1, @as(usize, @intCast(size)), file);
    if (bytes_read != @as(usize, @intCast(size))) {
        allocator.free(content);
        return null;
    }
    return content;
}

fn write_file_content(allocator: std.mem.Allocator, path: []const u8, content: []const u8) !void {
    const path_z = try c_path_z(allocator, path);
    defer allocator.free(path_z);
    const file = c.fopen(path_z.ptr, "wb") orelse return error.FileWriteFailed;
    defer _ = c.fclose(file);

    const written = c.fwrite(content.ptr, 1, content.len, file);
    if (written != content.len) return error.FileWriteFailed;
}

fn c_remove(path: []const u8) void {
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = c.remove(&buf);
}

fn c_mkdir_p(allocator: std.mem.Allocator, path: []const u8) !void {
    const cmd = try std.fmt.allocPrint(allocator, "mkdir -p {s}", .{path});
    defer allocator.free(cmd);
    const cmd_z = try c_path_z(allocator, cmd);
    defer allocator.free(cmd_z);
    _ = c.system(cmd_z.ptr);
}

pub fn load_index_scope(allocator: std.mem.Allocator, project_root: []const u8) !?IndexScope {
    const path = try scope_path(allocator, project_root);
    defer allocator.free(path);

    const content = (try read_file_content(allocator, path)) orelse return null;
    defer allocator.free(content);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch return null;
    defer parsed.deinit();

    const obj = switch (parsed.value) {
        .object => |o| o,
        else => return null,
    };

    const paths_value = obj.get("paths") orelse return null;
    const paths_array = switch (paths_value) {
        .array => |a| a,
        else => return null,
    };

    if (paths_array.items.len == 0) return null;

    var paths = try allocator.alloc([]const u8, paths_array.items.len);
    errdefer allocator.free(paths);

    for (paths_array.items, 0..) |item, i| {
        paths[i] = switch (item) {
            .string => |s| try allocator.dupe(u8, s),
            else => {
                for (paths[0..i]) |p| allocator.free(p);
                allocator.free(paths);
                return null;
            },
        };
    }

    return IndexScope{ .paths = paths };
}

pub fn save_index_scope(allocator: std.mem.Allocator, project_root: []const u8, paths: ?[]const []const u8) !void {
    const path = try scope_path(allocator, project_root);
    defer allocator.free(path);

    if (paths == null or paths.?.len == 0) {
        c_remove(path);
        return;
    }

    const dir_path = std.fs.path.dirname(path) orelse ".";
    try c_mkdir_p(allocator, dir_path);

    var json_array = std.json.Array.init(allocator);
    defer json_array.deinit();

    for (paths.?) |p| {
        try json_array.append(.{ .string = p });
    }

    var json_obj = std.json.Value{ .object = .empty };
    try json_obj.object.put(allocator, "paths", .{ .array = json_array });

    // Use Stringify.valueAlloc to serialize JSON to string
    const json_str = try std.json.Stringify.valueAlloc(allocator, json_obj, .{ .whitespace = .indent_2 });
    defer allocator.free(json_str);

    // Add newline
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(allocator);
    try buffer.appendSlice(allocator, json_str);
    try buffer.append(allocator, '\n');

    try write_file_content(allocator, path, buffer.items);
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
