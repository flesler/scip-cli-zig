const std = @import("std");
const c = @import("c");
const project = @import("project.zig");

pub const INDEX_DB = "index.db";
pub const INDEX_DB_NEXT = "index.db.next";
pub const CACHE_SLUG_MAX_LEN = 48;
pub const INDEX_LOCK = ".index.lock";
pub const ROOT_HASH_LEN = 12;

pub fn realpath_alloc(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const path_z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(path_z[0..path.len], path);
    defer allocator.free(path_z);

    const resolved = c.realpath(path_z.ptr, null);
    if (resolved == null) return error.FileNotFound;
    defer c.free(resolved);
    return try allocator.dupe(u8, std.mem.span(resolved));
}

fn c_path_z(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    const z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(z[0..path.len], path);
    return z;
}

pub fn mkdir_p(allocator: std.mem.Allocator, path: []const u8) !void {
    const cmd = try std.fmt.allocPrint(allocator, "mkdir -p {s}", .{path});
    defer allocator.free(cmd);
    const cmd_z = try c_path_z(allocator, cmd);
    defer allocator.free(cmd_z);
    _ = c.system(cmd_z.ptr);
}

pub fn project_root_hash(allocator: std.mem.Allocator, project_root: []const u8) ![]const u8 {
    const resolved = try realpath_alloc(allocator, project_root);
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
    const resolved = try realpath_alloc(allocator, project_root);
    defer allocator.free(resolved);

    const basename = std.fs.path.basename(resolved);
    var slug: std.ArrayList(u8) = .empty;
    defer slug.deinit(allocator);

    for (basename) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '.' or ch == '_' or ch == '-') {
            try slug.append(allocator, ch);
        } else {
            try slug.append(allocator, '-');
        }
    }

    if (slug.items.len > CACHE_SLUG_MAX_LEN) {
        slug.items.len = CACHE_SLUG_MAX_LEN;
    }

    while (slug.items.len > 0 and slug.items[slug.items.len - 1] == '-') {
        slug.items.len -= 1;
    }

    if (slug.items.len == 0) {
        try slug.appendSlice(allocator, "project");
    }

    const digest = try project_root_hash(allocator, project_root);
    defer allocator.free(digest);

    return try std.fmt.allocPrint(allocator, "{s}-{s}", .{ slug.items, digest[0..6] });
}

pub fn cache_base(allocator: std.mem.Allocator) ![]const u8 {
    if (c.getenv("SCIP_CLI_CACHE")) |raw| {
        return try allocator.dupe(u8, std.mem.span(raw));
    }
    const home_c = c.getenv("HOME") orelse return error.NoHomeDir;
    return try std.fs.path.join(allocator, &.{ std.mem.span(home_c), ".cache", "scip-cli" });
}

pub fn get_cache_dir(allocator: std.mem.Allocator, project_root: []const u8) ![]const u8 {
    const base = try cache_base(allocator);
    defer allocator.free(base);
    const slug = try project_cache_slug(allocator, project_root);
    defer allocator.free(slug);

    return try std.fs.path.join(allocator, &.{ base, "projects", slug });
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

    const db_path_z = try c_path_z(allocator, db_path);
    defer allocator.free(db_path_z);

    if (c.access(db_path_z.ptr, c.F_OK) != 0) {
        allocator.free(db_path);
        return null;
    }

    return db_path;
}

pub fn ensure_cache_dir(allocator: std.mem.Allocator, cache_dir: []const u8) !void {
    const dir_z = try c_path_z(allocator, cache_dir);
    defer allocator.free(dir_z);
    const cmd = try std.fmt.allocPrint(allocator, "mkdir -p {s}", .{cache_dir});
    defer allocator.free(cmd);
    const cmd_z = try c_path_z(allocator, cmd);
    defer allocator.free(cmd_z);
    _ = c.system(cmd_z.ptr);
}

fn c_remove(path: []const u8) void {
    var buf: [4096]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = c.remove(&buf);
}

pub fn remove_file(path: []const u8) void {
    c_remove(path);
}

pub fn index_build_lock(allocator: std.mem.Allocator, cache_dir: []const u8) !void {
    try ensure_cache_dir(allocator, cache_dir);
    const lock_path = try std.fs.path.join(allocator, &.{ cache_dir, INDEX_LOCK });
    defer allocator.free(lock_path);

    const lock_z = try c_path_z(allocator, lock_path);
    defer allocator.free(lock_z);

    const fd = c.open(lock_z.ptr, c.O_CREAT | c.O_WRONLY, @as(c_uint, 0o644));
    if (fd < 0) return error.LockFailed;
    _ = c.close(fd);
}

pub fn cleanup_in_progress_index(allocator: std.mem.Allocator, cache_dir: []const u8) !void {
    const next_db = try index_db_path(allocator, cache_dir, true);
    defer allocator.free(next_db);

    c_remove(next_db);

    const wal = try std.fmt.allocPrint(allocator, "{s}-wal", .{next_db});
    defer allocator.free(wal);
    c_remove(wal);

    const shm = try std.fmt.allocPrint(allocator, "{s}-shm", .{next_db});
    defer allocator.free(shm);
    c_remove(shm);
}

pub fn copy_file(allocator: std.mem.Allocator, src: []const u8, dst: []const u8) !void {
    const src_z = try c_path_z(allocator, src);
    defer allocator.free(src_z);
    const dst_z = try c_path_z(allocator, dst);
    defer allocator.free(dst_z);

    const src_file = c.fopen(src_z.ptr, "rb") orelse return error.FileNotFound;
    defer _ = c.fclose(src_file);

    const dst_file = c.fopen(dst_z.ptr, "wb") orelse return error.FileOpenFailed;
    defer _ = c.fclose(dst_file);

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = c.fread(&buf, 1, buf.len, src_file);
        if (n == 0) break;
        _ = c.fwrite(&buf, 1, n, dst_file);
    }
}

pub fn promote_next_index(allocator: std.mem.Allocator, cache_dir: []const u8) !void {
    const next_db = try index_db_path(allocator, cache_dir, true);
    defer allocator.free(next_db);

    const live_db = try index_db_path(allocator, cache_dir, false);
    defer allocator.free(live_db);

    const next_z = try c_path_z(allocator, next_db);
    defer allocator.free(next_z);
    if (c.access(next_z.ptr, c.F_OK) != 0) return error.NextIndexMissing;

    c_remove(live_db);

    const live_wal = try std.fmt.allocPrint(allocator, "{s}-wal", .{live_db});
    defer allocator.free(live_wal);
    c_remove(live_wal);

    const live_shm = try std.fmt.allocPrint(allocator, "{s}-shm", .{live_db});
    defer allocator.free(live_shm);
    c_remove(live_shm);

    const next_wal = try std.fmt.allocPrint(allocator, "{s}-wal", .{next_db});
    defer allocator.free(next_wal);
    c_remove(next_wal);

    const next_shm = try std.fmt.allocPrint(allocator, "{s}-shm", .{next_db});
    defer allocator.free(next_shm);
    c_remove(next_shm);

    const live_z = try c_path_z(allocator, live_db);
    defer allocator.free(live_z);

    if (c.rename(next_z.ptr, live_z.ptr) != 0) {
        return error.RenameFailed;
    }
}
