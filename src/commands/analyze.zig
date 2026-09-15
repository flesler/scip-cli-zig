const std = @import("std");
const session = @import("../session.zig");
const analyze = @import("../analyze.zig");
const sections = @import("../analyze/sections.zig");

pub fn main(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var sess = try session.setup(allocator);
    defer sess.deinit(allocator);

    var limit: usize = 20;
    var per_check_limit: ?usize = null;
    var include_tests = false;
    var priority: ?[]const u8 = null;
    var target: ?[]const u8 = null;
    var check_args: std.ArrayList([]const u8) = .empty;
    defer check_args.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--path")) {
            std.debug.print("Error: use analyze <path> for directory scope (not analyze --path)\n", .{});
            std.process.exit(1);
        } else if (std.mem.eql(u8, arg, "--limit")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --limit requires a value\n", .{});
                std.process.exit(1);
            }
            limit = std.fmt.parseInt(usize, args[i], 10) catch {
                std.debug.print("Error: --limit must be a positive integer\n", .{});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--per-check-limit")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --per-check-limit requires a value\n", .{});
                std.process.exit(1);
            }
            const parsed = std.fmt.parseInt(usize, args[i], 10) catch {
                std.debug.print("Error: --per-check-limit must be a positive integer\n", .{});
                std.process.exit(1);
            };
            if (parsed == 0) {
                std.debug.print("Error: --per-check-limit must be a positive integer\n", .{});
                std.process.exit(1);
            }
            per_check_limit = parsed;
        } else if (std.mem.eql(u8, arg, "--include-tests")) {
            include_tests = true;
        } else if (std.mem.eql(u8, arg, "--priority")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --priority requires a value\n", .{});
                std.process.exit(1);
            }
            priority = args[i];
        } else if (std.mem.eql(u8, arg, "--check")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("Error: --check requires a value\n", .{});
                std.process.exit(1);
            }
            try check_args.append(allocator, args[i]);
        } else {
            target = args[i];
        }
        i += 1;
    }

    _ = sections.parse_priorities(allocator, priority) catch {
        std.debug.print("Error: unknown analyze priority '{s}' (use high, medium, low or 1/2/3)\n", .{priority.?});
        std.process.exit(1);
    };

    const checks_slice: ?[]const []const u8 = if (check_args.items.len > 0) check_args.items else null;
    var unknown_part: ?[]const u8 = null;
    const check_keys = sections.parse_checks(allocator, checks_slice, &unknown_part) catch |err| {
        if (err == error.UnknownCheck) {
            const msg = sections.format_unknown_check_error(allocator, unknown_part.?) catch {
                std.debug.print("Error: unknown analyze check\n", .{});
                std.process.exit(1);
            };
            defer allocator.free(msg);
            if (unknown_part) |p| allocator.free(p);
            std.debug.print("{s}\n", .{msg});
            std.process.exit(1);
        }
        return err;
    };
    defer if (check_keys) |keys| {
        for (keys) |k| allocator.free(k);
        allocator.free(keys);
    };

    try analyze.run_all(allocator, io, sess.db, sess.project_root, limit, include_tests, priority, target, null, check_keys, per_check_limit);
}
