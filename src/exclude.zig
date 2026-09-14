const std = @import("std");
const c = @import("c");
const cache = @import("cache.zig");
const config = @import("config.zig");

pub const EXCLUDE_FILENAME = "index-exclude.json";

fn read_file(allocator: std.mem.Allocator, path: []const u8) !?[]const u8 {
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

pub fn load_persisted_exclude_globs(allocator: std.mem.Allocator, project_root: []const u8) ![]const []const u8 {
    const cache_dir = try cache.get_cache_dir(allocator, project_root);
    defer allocator.free(cache_dir);
    const path = try std.fs.path.join(allocator, &.{ cache_dir, EXCLUDE_FILENAME });
    defer allocator.free(path);

    const content = read_file(allocator, path) catch return &.{};
    if (content == null) return &.{};
    defer allocator.free(content.?);

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, content.?, .{}) catch return &.{};
    defer parsed.deinit();

    if (parsed.value != .object) return &.{};
    const globs_val = parsed.value.object.get("globs") orelse return &.{};
    if (globs_val != .array) return &.{};

    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    for (globs_val.array.items) |item| {
        if (item != .string) continue;
        try out.append(allocator, try allocator.dupe(u8, item.string));
    }
    return try out.toOwnedSlice(allocator);
}

pub fn save_persisted_exclude_globs(allocator: std.mem.Allocator, project_root: []const u8, globs: ?[]const []const u8) !void {
    const cache_dir = try cache.get_cache_dir(allocator, project_root);
    defer allocator.free(cache_dir);
    const path = try std.fs.path.join(allocator, &.{ cache_dir, EXCLUDE_FILENAME });
    defer allocator.free(path);

    const items = globs orelse &[_][]const u8{};
    if (items.len == 0) {
        cache.remove_file(path);
        return;
    }

    try cache.mkdir_p(allocator, cache_dir);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try body.appendSlice(allocator, "{\n  \"globs\": [\n");
    for (items, 0..) |glob, idx| {
        if (idx > 0) try body.appendSlice(allocator, ",\n");
        try body.appendSlice(allocator, "    \"");
        for (glob) |ch| {
            if (ch == '"' or ch == '\\') try body.append(allocator, '\\');
            try body.append(allocator, ch);
        }
        try body.append(allocator, '"');
    }
    try body.appendSlice(allocator, "\n  ]\n}\n");
    const with_newline = try body.toOwnedSlice(allocator);
    defer allocator.free(with_newline);

    const path_z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(path_z[0..path.len], path);
    defer allocator.free(path_z);

    const file = c.fopen(path_z.ptr, "wb");
    if (file == null) return error.FileOpenFailed;
    defer _ = c.fclose(file);
    _ = c.fwrite(with_newline.ptr, 1, with_newline.len, file);
}

pub fn resolve_exclude_globs(allocator: std.mem.Allocator, project_root: []const u8) ![]const []const u8 {
    const settings = try config.load_project_config(allocator, project_root);
    const persisted = try load_persisted_exclude_globs(allocator, project_root);
    defer {
        for (persisted) |g| allocator.free(g);
        allocator.free(persisted);
    }

    var merged: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (merged.items) |g| allocator.free(g);
        merged.deinit(allocator);
    }

    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    for (settings.exclude_globs) |glob| {
        if (glob.len == 0) continue;
        const gop = try seen.getOrPut(glob);
        if (!gop.found_existing) {
            try merged.append(allocator, try allocator.dupe(u8, glob));
        }
    }
    for (persisted) |glob| {
        if (glob.len == 0) continue;
        const gop = try seen.getOrPut(glob);
        if (!gop.found_existing) {
            try merged.append(allocator, try allocator.dupe(u8, glob));
        }
    }

    return try merged.toOwnedSlice(allocator);
}

fn normalize_path(path: []const u8) []const u8 {
    var start: usize = 0;
    if (path.len >= 1 and path[0] == '/') start = 1;
    return path[start..];
}

fn match_glob(text: []const u8, glob: []const u8) bool {
    if (glob.len == 0) return text.len == 0;
    if (glob[0] == '*') {
        if (glob.len >= 2 and glob[1] == '*') {
            if (glob.len >= 3 and glob[2] == '/') {
                const rest = glob[3..];
                var ti: usize = 0;
                while (true) {
                    if (match_glob(text[ti..], rest)) return true;
                    if (ti >= text.len) break;
                    const slash = std.mem.indexOfScalar(u8, text[ti..], '/');
                    if (slash == null) break;
                    ti += slash.? + 1;
                }
                return match_glob(text, rest);
            }
            return true;
        }
        var ti: usize = 0;
        while (true) {
            if (match_glob(text[ti..], glob[1..])) return true;
            if (ti >= text.len or text[ti] == '/') break;
            ti += 1;
        }
        return match_glob(text[ti..], glob[1..]);
    }
    if (text.len == 0) return false;
    if (glob[0] == '?') {
        if (text[0] == '/') return false;
        return match_glob(text[1..], glob[1..]);
    }
    if (glob[0] != text[0]) return false;
    return match_glob(text[1..], glob[1..]);
}

pub fn path_matches_glob(relative_path: []const u8, pattern: []const u8) bool {
    const path = normalize_path(relative_path);
    const glob = normalize_path(pattern);
    if (glob.len == 0) return false;

    const target = if (std.mem.indexOfScalar(u8, glob, '/') == null)
        std.fs.path.basename(path)
    else
        path;

    return match_glob(target, glob);
}

pub fn path_matches_any_glob(relative_path: []const u8, patterns: []const []const u8) bool {
    for (patterns) |pattern| {
        if (path_matches_glob(relative_path, pattern)) return true;
    }
    return false;
}

test "basename pattern" {
    try std.testing.expect(path_matches_glob("src/foo.test.ts", "*.test.ts"));
    try std.testing.expect(!path_matches_glob("src/foo.ts", "*.test.ts"));
}

test "recursive directory" {
    try std.testing.expect(path_matches_glob("src/__tests__/fixtureOnly.spec.ts", "**/__tests__/**"));
    try std.testing.expect(!path_matches_glob("src/helper.ts", "**/__tests__/**"));
}

test "full path pattern" {
    try std.testing.expect(path_matches_glob("tests/unit/a.ts", "tests/**"));
    try std.testing.expect(!path_matches_glob("src/tests/unit/a.ts", "tests/**"));
}
