const std = @import("std");
const debug = @import("debug.zig");
const c = @import("c");

pub const Db = struct {
    handle: *c.sqlite3,

    pub fn open(path: []const u8) !Db {
        var db: ?*c.sqlite3 = null;
        const path_z = try std.heap.c_allocator.allocSentinel(u8, path.len, 0);
        @memcpy(path_z[0..path.len], path);
        defer std.heap.c_allocator.free(path_z);

        const rc = c.sqlite3_open(path_z.ptr, &db);
        if (rc != c.SQLITE_OK) {
            return error.SqliteOpenFailed;
        }
        return Db{ .handle = db.? };
    }

    pub fn close(self: *Db) void {
        _ = c.sqlite3_close(self.handle);
    }

    pub fn configure_read_connection(self: *Db) void {
        _ = c.sqlite3_exec(self.handle, "PRAGMA query_only = ON;", null, null, null);
        _ = c.sqlite3_exec(self.handle, "PRAGMA temp_store = MEMORY;", null, null, null);
        _ = c.sqlite3_exec(self.handle, "PRAGMA cache_size = -64000;", null, null, null);
        // Temporarily disabled mmap_size to debug segfault
        // _ = c.sqlite3_exec(self.handle, "PRAGMA mmap_size = 268435456;", null, null, null);
    }

    pub fn debug_execute(self: *Db, sql: []const u8) !void {
        debug.debug_log("SQL: {s}", .{sql[0..@min(sql.len, 200)]});

        const sql_z = try std.heap.c_allocator.allocSentinel(u8, sql.len, 0);
        @memcpy(sql_z[0..sql.len], sql);
        defer std.heap.c_allocator.free(sql_z);

        const rc = c.sqlite3_exec(self.handle, sql_z.ptr, null, null, null);
        if (rc != c.SQLITE_OK) {
            return error.SqliteExecFailed;
        }
    }

    pub fn query_single(self: *Db, allocator: std.mem.Allocator, sql_str: []const u8) !?[]const u8 {
        const sql_z = try std.heap.c_allocator.allocSentinel(u8, sql_str.len, 0);
        @memcpy(sql_z[0..sql_str.len], sql_str);
        defer std.heap.c_allocator.free(sql_z);

        var stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(self.handle, sql_z.ptr, -1, &stmt, null);
        if (rc != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        defer _ = c.sqlite3_finalize(stmt);

        const step_rc = c.sqlite3_step(stmt);
        if (step_rc == c.SQLITE_ROW) {
            const text = c.sqlite3_column_text(stmt, 0);
            if (text) |t| {
                const c_str: [*c]const u8 = @ptrCast(t);
                const len = std.mem.len(c_str);
                return try allocator.dupe(u8, c_str[0..len]);
            }
            return null;
        } else if (step_rc == c.SQLITE_DONE) {
            return null;
        } else {
            return error.SqliteStepFailed;
        }
    }

    pub fn query_strings(self: *Db, allocator: std.mem.Allocator, sql_str: []const u8, params: []const []const u8) ![][]const u8 {
        var stmt = try self.prepare(sql_str);
        defer stmt.deinit();
        for (params, 0..) |param, i| {
            try stmt.bindText(@intCast(i + 1), param);
        }

        var rows: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (rows.items) |row| allocator.free(row);
            rows.deinit(allocator);
        }

        while (try stmt.step()) {
            try rows.append(allocator, try allocator.dupe(u8, stmt.columnText(0)));
        }
        return try rows.toOwnedSlice(allocator);
    }

    pub fn prepare(self: *Db, sql_str: []const u8) !Stmt {
        const sql_z = try std.heap.c_allocator.allocSentinel(u8, sql_str.len, 0);
        @memcpy(sql_z[0..sql_str.len], sql_str);
        defer std.heap.c_allocator.free(sql_z);

        var raw_stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(self.handle, sql_z.ptr, -1, &raw_stmt, null);
        if (rc != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        return Stmt{ .handle = raw_stmt.? };
    }
};

pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn deinit(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
    }

    pub fn step(self: *Stmt) !bool {
        const rc = c.sqlite3_step(self.handle);
        if (rc == c.SQLITE_ROW) return true;
        if (rc == c.SQLITE_DONE) return false;
        return error.SqliteStepFailed;
    }

    pub fn columnText(self: *Stmt, col: c_int) []const u8 {
        const text = c.sqlite3_column_text(self.handle, col);
        if (text) |t| {
            const c_str: [*c]const u8 = @ptrCast(t);
            const len = std.mem.len(c_str);
            return c_str[0..len];
        }
        return "";
    }

    pub fn columnInt64(self: *Stmt, col: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, col);
    }

    pub const ColumnType = enum { null, integer, float, text, blob };

    pub fn columnType(self: *Stmt, col: c_int) ColumnType {
        return switch (c.sqlite3_column_type(self.handle, col)) {
            c.SQLITE_NULL => .null,
            c.SQLITE_INTEGER => .integer,
            c.SQLITE_FLOAT => .float,
            c.SQLITE3_TEXT => .text,
            c.SQLITE_BLOB => .blob,
            else => .null,
        };
    }

    pub fn bindText(self: *Stmt, col: c_int, text: []const u8) !void {
        const rc = c.sqlite3_bind_text(self.handle, col, text.ptr, @intCast(text.len), c.SQLITE_TRANSIENT);
        if (rc != c.SQLITE_OK) {
            return error.SqliteBindFailed;
        }
    }

    pub fn bindInt64(self: *Stmt, col: c_int, val: i64) !void {
        const rc = c.sqlite3_bind_int64(self.handle, col, val);
        if (rc != c.SQLITE_OK) {
            return error.SqliteBindFailed;
        }
    }
};

pub fn escape_like(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);

    for (s) |ch| {
        if (ch == '%' or ch == '_') {
            try result.append(allocator, '\\');
        }
        try result.append(allocator, ch);
    }

    return result.toOwnedSlice(allocator);
}

test "escape_like" {
    const allocator = std.testing.allocator;

    const result1 = try escape_like(allocator, "hello");
    defer allocator.free(result1);
    try std.testing.expectEqualStrings("hello", result1);

    const result2 = try escape_like(allocator, "hello%world");
    defer allocator.free(result2);
    try std.testing.expectEqualStrings("hello\\%world", result2);

    const result3 = try escape_like(allocator, "hello_world");
    defer allocator.free(result3);
    try std.testing.expectEqualStrings("hello\\_world", result3);
}
