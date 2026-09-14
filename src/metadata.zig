const std = @import("std");
const c = @import("c");
const cache = @import("cache.zig");

pub const METADATA_FILENAME = "metadata.json";

pub const IndexMetadata = struct {
    scope_paths: ?[]const []const u8 = null,
    exclude_globs: ?[]const []const u8 = null,

    pub fn deinit(self: *IndexMetadata, allocator: std.mem.Allocator) void {
        if (self.scope_paths) |paths| {
            for (paths) |p| allocator.free(p);
            allocator.free(paths);
            self.scope_paths = null;
        }
        if (self.exclude_globs) |globs| {
            for (globs) |g| allocator.free(g);
            allocator.free(globs);
            self.exclude_globs = null;
        }
    }
};

pub const ListUpdate = union(enum) {
    unset,
    set: ?[]const []const u8,
};

pub fn metadata_path(allocator: std.mem.Allocator, project_root: []const u8) ![]const u8 {
    const cache_dir = try cache.get_cache_dir(allocator, project_root);
    defer allocator.free(cache_dir);
    return std.fs.path.join(allocator, &.{ cache_dir, METADATA_FILENAME });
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
    if (size < 0) return null;
    _ = c.fseek(file, 0, c.SEEK_SET);

    const content = try allocator.alloc(u8, @as(usize, @intCast(size)));
    const bytes_read = c.fread(content.ptr, 1, @as(usize, @intCast(size)), file);
    if (bytes_read != @as(usize, @intCast(size))) {
        allocator.free(content);
        return null;
    }
    return content;
}

fn file_exists(path: []const u8) bool {
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return c.access(&buf, c.F_OK) == 0;
}

fn write_file_content(allocator: std.mem.Allocator, path: []const u8, content: []const u8) !void {
    const path_z = try c_path_z(allocator, path);
    defer allocator.free(path_z);
    const file = c.fopen(path_z.ptr, "wb") orelse return error.FileWriteFailed;
    defer _ = c.fclose(file);

    const written = c.fwrite(content.ptr, 1, content.len, file);
    if (written != content.len) return error.FileWriteFailed;
}

fn read_string_list(
    allocator: std.mem.Allocator,
    section: ?std.json.Value,
    key: []const u8,
) !?[]const []const u8 {
    if (section == null) return null;
    const obj = switch (section.?) {
        .object => |o| o,
        else => return null,
    };

    const raw = obj.get(key) orelse return null;
    const arr = switch (raw) {
        .array => |a| a,
        else => return null,
    };
    if (arr.items.len == 0) return null;

    var items = try allocator.alloc([]const u8, arr.items.len);
    errdefer {
        for (items) |item| allocator.free(item);
        allocator.free(items);
    }

    for (arr.items, 0..) |item, i| {
        items[i] = switch (item) {
            .string => |s| try allocator.dupe(u8, s),
            else => return null,
        };
    }
    return items;
}

pub fn load_metadata(allocator: std.mem.Allocator, project_root: []const u8) !IndexMetadata {
    const path = try metadata_path(allocator, project_root);
    defer allocator.free(path);

    const content = (try read_file_content(allocator, path)) orelse return .{};
    defer allocator.free(content);

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, content, .{}) catch return .{};
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return .{},
    };

    const scope_paths = read_string_list(allocator, root.get("scope"), "paths") catch null;
    const exclude_globs = read_string_list(allocator, root.get("exclude"), "globs") catch null;

    return IndexMetadata{
        .scope_paths = scope_paths,
        .exclude_globs = exclude_globs,
    };
}

pub fn save_metadata(allocator: std.mem.Allocator, project_root: []const u8, metadata: IndexMetadata) !void {
    const path = try metadata_path(allocator, project_root);
    defer allocator.free(path);

    if ((metadata.scope_paths == null or metadata.scope_paths.?.len == 0) and
        (metadata.exclude_globs == null or metadata.exclude_globs.?.len == 0))
    {
        cache.remove_file(path);
        return;
    }

    const dir_path = std.fs.path.dirname(path) orelse ".";
    try cache.mkdir_p(allocator, dir_path);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try body.appendSlice(allocator, "{\n");

    var wrote_section = false;
    if (metadata.scope_paths) |paths| {
        if (paths.len > 0) {
            try append_json_string_array_section(allocator, &body, "scope", "paths", paths);
            wrote_section = true;
        }
    }

    if (metadata.exclude_globs) |globs| {
        if (globs.len > 0) {
            if (wrote_section) try body.appendSlice(allocator, ",\n");
            try append_json_string_array_section(allocator, &body, "exclude", "globs", globs);
        }
    }

    try body.appendSlice(allocator, "\n}\n");
    try write_file_content(allocator, path, body.items);
}

fn append_json_string_array_section(
    allocator: std.mem.Allocator,
    body: *std.ArrayList(u8),
    section: []const u8,
    key: []const u8,
    values: []const []const u8,
) !void {
    try body.appendSlice(allocator, "  \"");
    try body.appendSlice(allocator, section);
    try body.appendSlice(allocator, "\": {\n    \"");
    try body.appendSlice(allocator, key);
    try body.appendSlice(allocator, "\": [\n");
    for (values, 0..) |value, idx| {
        if (idx > 0) try body.appendSlice(allocator, ",\n");
        try body.appendSlice(allocator, "      \"");
        for (value) |ch| {
            if (ch == '"' or ch == '\\') try body.append(allocator, '\\');
            try body.append(allocator, ch);
        }
        try body.append(allocator, '"');
    }
    try body.appendSlice(allocator, "\n    ]\n  }");
}

fn owned_string_list(allocator: std.mem.Allocator, values: ?[]const []const u8) !?[]const []const u8 {
    if (values == null or values.?.len == 0) return null;
    var owned = try allocator.alloc([]const u8, values.?.len);
    errdefer allocator.free(owned);
    for (values.?, 0..) |value, i| {
        owned[i] = try allocator.dupe(u8, value);
    }
    return owned;
}

pub fn apply_metadata_updates(
    allocator: std.mem.Allocator,
    project_root: []const u8,
    fresh: bool,
    scope_paths: ListUpdate,
    exclude_globs: ListUpdate,
) !IndexMetadata {
    var scope: ?[]const []const u8 = null;
    var exclude: ?[]const []const u8 = null;
    var changed = fresh;

    if (fresh) {
        scope = null;
        exclude = null;
    } else {
        var current = try load_metadata(allocator, project_root);
        defer current.deinit(allocator);
        scope = current.scope_paths;
        exclude = current.exclude_globs;
        current.scope_paths = null;
        current.exclude_globs = null;
    }

    if (scope_paths != .unset) {
        changed = true;
        if (scope) |paths| {
            for (paths) |p| allocator.free(p);
            allocator.free(paths);
        }
        scope = try owned_string_list(allocator, scope_paths.set);
    }

    if (exclude_globs != .unset) {
        changed = true;
        if (exclude) |globs| {
            for (globs) |g| allocator.free(g);
            allocator.free(globs);
        }
        exclude = try owned_string_list(allocator, exclude_globs.set);
    }

    const result = IndexMetadata{
        .scope_paths = scope,
        .exclude_globs = exclude,
    };

    if (changed) {
        try save_metadata(allocator, project_root, result);
    }

    return result;
}

fn test_setup(allocator: std.mem.Allocator, tmp: std.testing.TmpDir) ![]const u8 {
    const root = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const cache_path = try std.fs.path.join(allocator, &.{ root, "cache" });
    try cache.mkdir_p(allocator, cache_path);
    const cache_z = try c_path_z(allocator, cache_path);
    defer allocator.free(cache_z);
    _ = c.setenv("SCIP_CLI_CACHE", cache_z.ptr, 1);
    allocator.free(cache_path);
    return root;
}

test "save and load round trip" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_setup(allocator, tmp);
    defer allocator.free(root);

    var metadata_val = IndexMetadata{
        .scope_paths = try owned_string_list(allocator, &[_][]const u8{"packages/api"}),
        .exclude_globs = try owned_string_list(allocator, &[_][]const u8{"**/*.test.ts"}),
    };
    defer metadata_val.deinit(allocator);

    try save_metadata(allocator, root, metadata_val);

    var loaded = try load_metadata(allocator, root);
    defer loaded.deinit(allocator);

    try std.testing.expect(loaded.scope_paths != null);
    try std.testing.expectEqualStrings("packages/api", loaded.scope_paths.?[0]);
    try std.testing.expect(loaded.exclude_globs != null);
    try std.testing.expectEqualStrings("**/*.test.ts", loaded.exclude_globs.?[0]);

    const path = try metadata_path(allocator, root);
    defer allocator.free(path);
    const content = try read_file_content(allocator, path);
    try std.testing.expect(content != null);
    defer allocator.free(content.?);
    try std.testing.expect(std.mem.indexOf(u8, content.?, "\"scope\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, content.?, "\"exclude\"") != null);
}

test "empty metadata deletes file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_setup(allocator, tmp);
    defer allocator.free(root);

    var metadata_val = IndexMetadata{
        .scope_paths = try owned_string_list(allocator, &[_][]const u8{"packages/api"}),
        .exclude_globs = null,
    };
    defer metadata_val.deinit(allocator);
    try save_metadata(allocator, root, metadata_val);

    try save_metadata(allocator, root, .{});

    const path = try metadata_path(allocator, root);
    defer allocator.free(path);
    try std.testing.expect(!file_exists(path));
}

test "apply preserves unchanged slices" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_setup(allocator, tmp);
    defer allocator.free(root);

    var initial = IndexMetadata{
        .scope_paths = try owned_string_list(allocator, &[_][]const u8{"packages/api"}),
        .exclude_globs = try owned_string_list(allocator, &[_][]const u8{"tests/**"}),
    };
    defer initial.deinit(allocator);
    try save_metadata(allocator, root, initial);

    var updated = try apply_metadata_updates(
        allocator,
        root,
        false,
        .unset,
        .{ .set = &.{"**/*.spec.ts"} },
    );
    defer updated.deinit(allocator);

    var loaded = try load_metadata(allocator, root);
    defer loaded.deinit(allocator);
    try std.testing.expectEqualStrings("packages/api", loaded.scope_paths.?[0]);
    try std.testing.expectEqualStrings("**/*.spec.ts", loaded.exclude_globs.?[0]);
}

test "fresh clears metadata" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_setup(allocator, tmp);
    defer allocator.free(root);

    var initial = IndexMetadata{
        .scope_paths = try owned_string_list(allocator, &[_][]const u8{"packages/api"}),
        .exclude_globs = try owned_string_list(allocator, &[_][]const u8{"tests/**"}),
    };
    defer initial.deinit(allocator);
    try save_metadata(allocator, root, initial);

    var updated = try apply_metadata_updates(allocator, root, true, .unset, .unset);
    defer updated.deinit(allocator);

    var loaded = try load_metadata(allocator, root);
    defer loaded.deinit(allocator);
    try std.testing.expect(loaded.scope_paths == null);
    try std.testing.expect(loaded.exclude_globs == null);

    const path = try metadata_path(allocator, root);
    defer allocator.free(path);
    try std.testing.expect(!file_exists(path));
}

test "fresh with exclude only" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_setup(allocator, tmp);
    defer allocator.free(root);

    var initial = IndexMetadata{
        .scope_paths = try owned_string_list(allocator, &[_][]const u8{"packages/api"}),
        .exclude_globs = null,
    };
    defer initial.deinit(allocator);
    try save_metadata(allocator, root, initial);

    const exclude_only = [_][]const u8{"tests/**"};
    var updated = try apply_metadata_updates(
        allocator,
        root,
        true,
        .unset,
        .{ .set = &exclude_only },
    );
    defer updated.deinit(allocator);

    var loaded = try load_metadata(allocator, root);
    defer loaded.deinit(allocator);
    try std.testing.expect(loaded.scope_paths == null);
    try std.testing.expectEqualStrings("tests/**", loaded.exclude_globs.?[0]);
}

test "bare exclude clears slice" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const root = try test_setup(allocator, tmp);
    defer allocator.free(root);

    var initial = IndexMetadata{
        .scope_paths = try owned_string_list(allocator, &[_][]const u8{"packages/api"}),
        .exclude_globs = try owned_string_list(allocator, &[_][]const u8{"tests/**"}),
    };
    defer initial.deinit(allocator);
    try save_metadata(allocator, root, initial);

    const empty_exclude: []const []const u8 = &.{};
    var updated = try apply_metadata_updates(
        allocator,
        root,
        false,
        .unset,
        .{ .set = empty_exclude },
    );
    defer updated.deinit(allocator);

    var loaded = try load_metadata(allocator, root);
    defer loaded.deinit(allocator);
    try std.testing.expectEqualStrings("packages/api", loaded.scope_paths.?[0]);
    try std.testing.expect(loaded.exclude_globs == null);
}
