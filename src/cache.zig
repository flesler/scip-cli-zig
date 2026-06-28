const std = @import("std");
const project = @import("project.zig");

pub const INDEX_DB = "index.db";
pub const INDEX_DB_NEXT = "index.db.next";
pub const CACHE_SLUG_MAX_LEN = 48;
pub const INDEX_LOCK = ".index.lock";
pub const ROOT_HASH_LEN = 12;

pub fn project_root_hash(allocator: std.mem.Allocator, project_root: []const u8) ![]const u8 {
    const resolved = try std.fs.cwd().realpathAlloc(allocator, project_root);
    defer allocator.free(resolved);

    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(resolved, &hash, .{});

    const hex = try allocator.alloc(u8, ROOT_HASH_LEN);
    const hex_chars = "0123456789abcdef";
    for (0..6) |i| {
        hex[i * 2] = hex_chars[hash[i] >> 4];
        hex[i * 2 + 1] = hex_chars[hash[i] & 0x0f];
    }
    return hex;
}

pub fn project_cache_slug(allocator: std.mem.Allocator, project_root: []const u8) ![]const u8 {
    const resolved = try std.fs.cwd().realpathAlloc(allocator, project_root);
    defer allocator.free(resolved);

    const basename = std.fs.path.basename(resolved);
    var slug = std.ArrayList(u8).init(allocator);
    errdefer slug.deinit();

    for (basename) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-') {
            try slug.append(c);
        } else {
            try slug.append('-');
        }
    }

    if (slug.items.len > CACHE_SLUG_MAX_LEN) {
        slug.items.len = CACHE_SLUG_MAX_LEN;
    }

    while (slug.items.len > 0 and slug.items[slug.items.len - 1] == '-') {
        slug.items.len -= 1;
    }

    if (slug.items.len == 0) {
        try slug.appendSlice("project");
    }

    const digest = try project_root_hash(allocator, project_root);
    defer allocator.free(digest);

    return try std.fmt.allocPrint(allocator, "{s}-{s}", .{ slug.items, digest[0..6] });
}

pub fn get_cache_dir(allocator: std.mem.Allocator, project_root: []const u8) ![]const u8 {
    const home = std.posix.getenv("HOME") orelse return error.NoHomeDir;
    const slug = try project_cache_slug(allocator, project_root);
    defer allocator.free(slug);

    return try std.fs.path.join(allocator, &.{ home, ".cache", "scip-cli", "projects", slug });
}

pub fn index_db_path(allocator: std.mem.Allocator, cache_dir: []const u8, replace: bool) ![]const u8 {
    const filename = if (replace) INDEX_DB_NEXT else INDEX_DB;
    return try std.fs.path.join(allocator, &.{ cache_dir, filename });
}

pub fn find_db(allocator: std.mem.Allocator, project_root: ?[]const u8) !?[]const u8 {
    const root = project_root orelse try project.find_project_root(allocator, null) orelse return null;
    defer if (project_root == null) allocator.free(root);

    const cache_dir = try get_cache_dir(allocator, root);
    defer allocator.free(cache_dir);

    const db_path = try index_db_path(allocator, cache_dir, false);
    errdefer allocator.free(db_path);

    std.fs.cwd().access(db_path, .{}) catch {
        allocator.free(db_path);
        return null;
    };

    return db_path;
}

pub fn index_build_lock(allocator: std.mem.Allocator, cache_dir: []const u8) !std.fs.File {
    try std.fs.cwd().makePath(cache_dir);
    const lock_path = try std.fs.path.join(allocator, &.{ cache_dir, INDEX_LOCK });
    defer allocator.free(lock_path);

    const lock_file = try std.fs.cwd().createFile(lock_path, .{});
    errdefer lock_file.close();

    try std.posix.flock(lock_file.handle, std.posix.LOCK.EX);
    return lock_file;
}

pub fn cleanup_in_progress_index(allocator: std.mem.Allocator, cache_dir: []const u8) !void {
    const next_db = try index_db_path(allocator, cache_dir, true);
    defer allocator.free(next_db);

    std.fs.cwd().deleteFile(next_db) catch {};
    std.fs.cwd().deleteFile(try std.fmt.allocPrint(allocator, "{s}-wal", .{next_db})) catch {};
    std.fs.cwd().deleteFile(try std.fmt.allocPrint(allocator, "{s}-shm", .{next_db})) catch {};
}

pub fn promote_next_index(allocator: std.mem.Allocator, cache_dir: []const u8) !void {
    const next_db = try index_db_path(allocator, cache_dir, true);
    defer allocator.free(next_db);

    const live_db = try index_db_path(allocator, cache_dir, false);
    defer allocator.free(live_db);

    std.fs.cwd().access(next_db, .{}) catch return error.NextIndexMissing;

    std.fs.cwd().deleteFile(live_db) catch {};
    std.fs.cwd().deleteFile(try std.fmt.allocPrint(allocator, "{s}-wal", .{live_db})) catch {};
    std.fs.cwd().deleteFile(try std.fmt.allocPrint(allocator, "{s}-shm", .{live_db})) catch {};

    std.fs.cwd().deleteFile(try std.fmt.allocPrint(allocator, "{s}-wal", .{next_db})) catch {};
    std.fs.cwd().deleteFile(try std.fmt.allocPrint(allocator, "{s}-shm", .{next_db})) catch {};

    try std.fs.cwd().rename(next_db, live_db);
}
