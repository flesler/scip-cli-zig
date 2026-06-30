const std = @import("std");
const c = @import("c");
const version = @import("version.zig");

pub const SCIP_RELEASES_API = "https://api.github.com/repos/scip-code/scip/releases";
pub const SCIP_PINNED_MINOR = "0.8";
pub const SCIP_RELEASE_FALLBACK_TAG = "v0.8.1";
pub const MIN_SCIP_VERSION_MAJOR: u32 = 0;
pub const MIN_SCIP_VERSION_MINOR: u32 = 8;
pub const MIN_SCIP_VERSION_PATCH: u32 = 0;

pub const ScipVersion = struct { major: u32, minor: u32, patch: u32 };

pub fn cached_scip_path(allocator: std.mem.Allocator) ![]const u8 {
    const home_c = c.getenv("HOME") orelse return error.NoHomeDir;
    const home = std.mem.span(home_c);
    return std.fs.path.join(allocator, &.{ home, ".cache", "scip-cli", "bin", "scip" });
}

pub fn parse_scip_version(output: []const u8) ?ScipVersion {
    var iter = std.mem.splitSequence(u8, output, "v");
    _ = iter.next();
    const version_part = iter.next() orelse return null;
    
    var parts = std.mem.splitSequence(u8, version_part, ".");
    const major_str = parts.next() orelse return null;
    const minor_str = parts.next() orelse return null;
    const patch_str = parts.next() orelse return null;
    
    const major = std.fmt.parseInt(u32, major_str, 10) catch return null;
    const minor = std.fmt.parseInt(u32, minor_str, 10) catch return null;
    const patch = std.fmt.parseInt(u32, patch_str, 10) catch return null;
    
    return .{ .major = major, .minor = minor, .patch = patch };
}

pub fn scip_version_at(allocator: std.mem.Allocator, path: []const u8) ?ScipVersion {
    const path_z = allocator.allocSentinel(u8, path.len, 0) catch return null;
    defer allocator.free(path_z);
    @memcpy(path_z[0..path.len], path);
    
    const stdout_path = std.fmt.allocPrint(allocator, "/tmp/scip-cli-version-{d}", .{c.getpid()}) catch return null;
    defer allocator.free(stdout_path);
    const stdout_path_z = allocator.allocSentinel(u8, stdout_path.len, 0) catch return null;
    defer allocator.free(stdout_path_z);
    @memcpy(stdout_path_z[0..stdout_path.len], stdout_path);
    
    const cmd = std.fmt.allocPrint(allocator, "{s} --version > {s} 2>&1", .{ path, stdout_path }) catch return null;
    defer allocator.free(cmd);
    const cmd_z = allocator.allocSentinel(u8, cmd.len, 0) catch return null;
    defer allocator.free(cmd_z);
    @memcpy(cmd_z[0..cmd.len], cmd);
    
    const exit_code = c.system(cmd_z.ptr);
    if (exit_code != 0) return null;
    
    const content = read_file_or_empty(allocator, stdout_path);
    defer allocator.free(content);
    
    _ = c.unlink(stdout_path_z.ptr);
    
    return parse_scip_version(content);
}

fn read_file_or_empty(allocator: std.mem.Allocator, path: []const u8) []const u8 {
    const path_z = allocator.allocSentinel(u8, path.len, 0) catch return "";
    @memcpy(path_z[0..path.len], path);
    defer allocator.free(path_z);
    
    const file = c.fopen(path_z.ptr, "r") orelse return "";
    defer _ = c.fclose(file);
    
    _ = c.fseek(file, 0, c.SEEK_END);
    const size = c.ftell(file);
    _ = c.fseek(file, 0, c.SEEK_SET);
    
    if (size <= 0) return "";
    
    const buf = allocator.alloc(u8, @intCast(size)) catch return "";
    const bytes_read = c.fread(buf.ptr, 1, @intCast(size), file);
    if (bytes_read != @as(usize, @intCast(size))) {
        allocator.free(buf);
        return "";
    }
    
    return buf;
}

pub fn path_scip_binary(allocator: std.mem.Allocator) ?[]const u8 {
    const path_env_c = c.getenv("PATH") orelse return null;
    const path_env = std.mem.span(path_env_c);
    var iter = std.mem.splitSequence(u8, path_env, ":");
    
    while (iter.next()) |dir| {
        const candidate = std.fs.path.join(allocator, &.{ dir, "scip" }) catch continue;
        
        const candidate_z = allocator.allocSentinel(u8, candidate.len, 0) catch {
            allocator.free(candidate);
            continue;
        };
        @memcpy(candidate_z[0..candidate.len], candidate);
        defer allocator.free(candidate_z);
        
        if (c.access(candidate_z.ptr, c.F_OK) == 0) {
            return candidate;
        }
        allocator.free(candidate);
    }
    
    return null;
}

pub fn ensure_scip_binary(allocator: std.mem.Allocator) ![]const u8 {
    const cached = try cached_scip_path(allocator);
    
    const cached_z = allocator.allocSentinel(u8, cached.len, 0) catch {
        allocator.free(cached);
        return error.OutOfMemory;
    };
    @memcpy(cached_z[0..cached.len], cached);
    defer allocator.free(cached_z);
    
    if (c.access(cached_z.ptr, c.F_OK) == 0) {
        if (scip_version_at(allocator, cached)) |ver| {
            if (ver.major >= MIN_SCIP_VERSION_MAJOR and 
                ver.minor >= MIN_SCIP_VERSION_MINOR and 
                ver.patch >= MIN_SCIP_VERSION_PATCH) {
                return cached;
            }
        }
    }
    allocator.free(cached);
    
    if (path_scip_binary(allocator)) |path_binary| {
        if (scip_version_at(allocator, path_binary)) |ver| {
            if (ver.major >= MIN_SCIP_VERSION_MAJOR and 
                ver.minor >= MIN_SCIP_VERSION_MINOR and 
                ver.patch >= MIN_SCIP_VERSION_PATCH) {
                return path_binary;
            }
        }
        allocator.free(path_binary);
    }
    
    std.debug.print("Error: scip CLI not found. Please install from https://github.com/scip-code/scip/releases\n", .{});
    return error.ScipBinaryNotFound;
}

test "parse_scip_version" {
    const result = parse_scip_version("scip version v0.8.1") orelse return error.TestFailed;
    try std.testing.expectEqual(@as(u32, 0), result.major);
    try std.testing.expectEqual(@as(u32, 8), result.minor);
    try std.testing.expectEqual(@as(u32, 1), result.patch);
}
