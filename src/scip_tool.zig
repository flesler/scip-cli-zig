const std = @import("std");
const version = @import("version.zig");

pub const SCIP_RELEASES_API = "https://api.github.com/repos/scip-code/scip/releases";
pub const SCIP_PINNED_MINOR = "0.8";
pub const SCIP_RELEASE_FALLBACK_TAG = "v0.8.1";
pub const MIN_SCIP_VERSION = struct { major: u32 = 0, minor: u32 = 8, patch: u32 = 0 };

pub fn cached_scip_path(allocator: std.mem.Allocator) ![]const u8 {
    const home = std.posix.getenv("HOME") orelse return error.NoHomeDir;
    return std.fs.path.join(allocator, &.{ home, ".cache", "scip-cli", "bin", "scip" });
}

pub fn parse_scip_version(output: []const u8) ?struct { major: u32, minor: u32, patch: u32 } {
    var iter = std.mem.split(u8, output, "v");
    _ = iter.next();
    const version_part = iter.next() orelse return null;
    
    var parts = std.mem.split(u8, version_part, ".");
    const major_str = parts.next() orelse return null;
    const minor_str = parts.next() orelse return null;
    const patch_str = parts.next() orelse return null;
    
    const major = std.fmt.parseInt(u32, major_str, 10) catch return null;
    const minor = std.fmt.parseInt(u32, minor_str, 10) catch return null;
    const patch = std.fmt.parseInt(u32, patch_str, 10) catch return null;
    
    return .{ .major = major, .minor = minor, .patch = patch };
}

pub fn scip_version_at(allocator: std.mem.Allocator, path: []const u8) ?struct { major: u32, minor: u32, patch: u32 } {
    var child = std.process.Child.init(&.{ path, "--version" }, allocator);
    child.stdout_behavior = .pipe;
    child.stderr_behavior = .pipe;
    
    child.spawn() catch return null;
    
    const stdout = child.stdout.?.reader().readAllAlloc(allocator, 1024) catch return null;
    defer allocator.free(stdout);
    
    const stderr = child.stderr.?.reader().readAllAlloc(allocator, 1024) catch return null;
    defer allocator.free(stderr);
    
    const term = child.wait() catch return null;
    if (term.Exited != 0) return null;
    
    const combined = std.fmt.allocPrint(allocator, "{s}{s}", .{ stdout, stderr }) catch return null;
    defer allocator.free(combined);
    
    return parse_scip_version(combined);
}

pub fn path_scip_binary(allocator: std.mem.Allocator) ?[]const u8 {
    const path_env = std.posix.getenv("PATH") orelse return null;
    var iter = std.mem.split(u8, path_env, ":");
    
    while (iter.next()) |dir| {
        const candidate = std.fs.path.join(allocator, &.{ dir, "scip" }) catch continue;
        if (std.fs.cwd().access(candidate, .{})) {
            return candidate;
        }
        allocator.free(candidate);
    }
    
    return null;
}

pub fn ensure_scip_binary(allocator: std.mem.Allocator) ![]const u8 {
    const cached = try cached_scip_path(allocator);
    
    if (std.fs.cwd().access(cached, .{})) {
        if (scip_version_at(allocator, cached)) |ver| {
            if (ver.major >= MIN_SCIP_VERSION.major and 
                ver.minor >= MIN_SCIP_VERSION.minor and 
                ver.patch >= MIN_SCIP_VERSION.patch) {
                return cached;
            }
        }
    }
    
    if (path_scip_binary(allocator)) |path_binary| {
        if (scip_version_at(allocator, path_binary)) |ver| {
            if (ver.major >= MIN_SCIP_VERSION.major and 
                ver.minor >= MIN_SCIP_VERSION.minor and 
                ver.patch >= MIN_SCIP_VERSION.patch) {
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
