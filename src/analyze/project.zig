const std = @import("std");
const sql = @import("../sql.zig");
const sections = @import("sections.zig");
const cycles = @import("cycles.zig");
const unreferenced = @import("unreferenced.zig");
const dead_exports = @import("dead_exports.zig");
const dead_files = @import("dead_files.zig");
const stale_types = @import("stale_types.zig");
const same_file_only = @import("same_file_only.zig");
const test_only = @import("test_only.zig");
const top_coupling = @import("top_coupling.zig");
const bottlenecks = @import("bottlenecks.zig");
const hotspots = @import("hotspots.zig");

fn scope_suffix(allocator: std.mem.Allocator, scope: ?[]const u8) ![]const u8 {
    if (scope) |s| {
        return std.fmt.allocPrint(allocator, " [{s}]", .{s});
    }
    return allocator.dupe(u8, "");
}

pub fn run_all(
    allocator: std.mem.Allocator,
    db: *sql.Db,
    limit: usize,
    include_tests: bool,
    scope: ?[]const u8,
    priorities: ?[]const sections.Priority,
    budget: *sections.RowBudget,
    check_keys: ?[]const []const u8,
    per_check_limit: ?usize,
) ![]sections.RenderedSection {
    const suffix = try scope_suffix(allocator, scope);
    defer allocator.free(suffix);

    const title_cycles = try std.fmt.allocPrint(allocator, "Cycles (file dependencies){s}", .{suffix});
    defer allocator.free(title_cycles);
    const title_unref = try std.fmt.allocPrint(allocator, "Unreferenced symbols (no refs){s}", .{suffix});
    defer allocator.free(title_unref);
    const title_dead = try std.fmt.allocPrint(allocator, "Dead exports (no in-file or external use){s}", .{suffix});
    defer allocator.free(title_dead);
    const title_dead_files = try std.fmt.allocPrint(allocator, "Dead files (no importers){s}", .{suffix});
    defer allocator.free(title_dead_files);
    const title_stale = try std.fmt.allocPrint(allocator, "Stale types (no external consumers){s}", .{suffix});
    defer allocator.free(title_stale);
    const title_same = try std.fmt.allocPrint(allocator, "Same-file only (in-file use, not exported){s}", .{suffix});
    defer allocator.free(title_same);
    const title_test = try std.fmt.allocPrint(allocator, "Test-only consumers (index may miss same-file calls){s}", .{suffix});
    defer allocator.free(title_test);
    const title_coupling = try std.fmt.allocPrint(allocator, "Top coupling (file pairs){s}", .{suffix});
    defer allocator.free(title_coupling);
    const title_bottleneck = try std.fmt.allocPrint(allocator, "Bottlenecks (fan-in x fan-out){s}", .{suffix});
    defer allocator.free(title_bottleneck);
    const title_hot = try std.fmt.allocPrint(allocator, "Hotspots (most referenced){s}", .{suffix});
    defer allocator.free(title_hot);

    const checks = [_]sections.Check{
        .{ .key = "cycles", .priority = .high, .title = title_cycles, .run = cycles.run },
        .{ .key = "unreferenced", .priority = .high, .title = title_unref, .run = unreferenced.run },
        .{ .key = "dead_exports", .priority = .high, .title = title_dead, .run = dead_exports.run },
        .{ .key = "dead_files", .priority = .high, .title = title_dead_files, .run = dead_files.run },
        .{ .key = "stale_types", .priority = .high, .title = title_stale, .run = stale_types.run },
        .{ .key = "same_file_only", .priority = .medium, .title = title_same, .run = same_file_only.run },
        .{ .key = "test_only", .priority = .low, .title = title_test, .run = test_only.run },
        .{ .key = "top_coupling", .priority = .low, .title = title_coupling, .run = top_coupling.run },
        .{ .key = "bottlenecks", .priority = .low, .title = title_bottleneck, .run = bottlenecks.run },
        .{ .key = "hotspots", .priority = .low, .title = title_hot, .run = hotspots.run },
    };

    return try sections.run_checks(allocator, &checks, db, limit, priorities, include_tests, scope, budget, check_keys, per_check_limit);
}
