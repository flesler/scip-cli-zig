const std = @import("std");
const c = @import("c");

pub fn main(allocator: std.mem.Allocator, args: []const []const u8) !void {
    _ = args;

    // Find SKILL.md relative to the executable using C readlink
    var exe_path_buf: [4096]u8 = undefined;
    const exe_path_cstr = "/proc/self/exe";
    const len = c.readlink(exe_path_cstr, &exe_path_buf, exe_path_buf.len);
    if (len < 0) {
        std.debug.print("Error: Could not determine executable path\n", .{});
        std.process.exit(1);
    }
    const exe_path = exe_path_buf[0..@as(usize, @intCast(len))];

    const exe_dir = std.fs.path.dirname(exe_path) orelse ".";
    const skill_path = std.fs.path.join(allocator, &.{ exe_dir, "..", "share", "scip-cli", "SKILL.md" }) catch {
        std.debug.print("Error: Could not construct SKILL.md path\n", .{});
        std.process.exit(1);
    };
    defer allocator.free(skill_path);

    // Use C file I/O since std.fs.cwd() doesn't exist in 0.17.0-dev
    const skill_path_z = try allocator.allocSentinel(u8, skill_path.len, 0);
    @memcpy(skill_path_z[0..skill_path.len], skill_path);
    defer allocator.free(skill_path_z);

    const file = c.fopen(skill_path_z.ptr, "r");
    if (file == null) {
        std.debug.print("Error: SKILL.md not found in package\n", .{});
        std.process.exit(1);
    }
    defer _ = c.fclose(file);

    // Get file size
    _ = c.fseek(file, 0, c.SEEK_END);
    const file_size = c.ftell(file);
    _ = c.fseek(file, 0, c.SEEK_SET);

    const content = try allocator.alloc(u8, @as(usize, @intCast(file_size)));
    defer allocator.free(content);

    const bytes_read = c.fread(content.ptr, 1, @as(usize, @intCast(file_size)), file);
    if (bytes_read != @as(usize, @intCast(file_size))) {
        std.debug.print("Error: Could not read SKILL.md\n", .{});
        std.process.exit(1);
    }

    std.debug.print("{s}", .{content});
}
