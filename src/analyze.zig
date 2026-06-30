const std = @import("std");
const sql = @import("sql.zig");
const common = @import("analyze/common.zig");
const cycles = @import("analyze/cycles.zig");
const dead_exports = @import("analyze/dead_exports.zig");
const hotspots = @import("analyze/hotspots.zig");
const stale_types = @import("analyze/stale_types.zig");

pub const Section = enum {
    cycles,
    dead_exports,
    hotspots,
    stale_types,
};

pub fn run(allocator: std.mem.Allocator, db: *sql.Db, sections: []const Section, limit: usize, include_tests: bool) !void {
    for (sections) |section| {
        const result = switch (section) {
            .cycles => try cycles.cycles(allocator, db, limit, include_tests),
            .dead_exports => try dead_exports.dead_exports(allocator, db, limit, include_tests),
            .hotspots => try hotspots.hotspots(allocator, db, limit, include_tests),
            .stale_types => try stale_types.stale_types(allocator, db, limit, include_tests),
        };

        print_section(result);
    }
}

fn print_section(result: common.SectionResult) void {
    std.debug.print("\n## {s}\n", .{result.title});

    if (result.preface) |preface| {
        std.debug.print("{s}\n", .{preface});
    }

    for (result.lines) |line| {
        std.debug.print("  {s}\n", .{line});
    }
}

pub fn run_all(allocator: std.mem.Allocator, db: *sql.Db, limit: usize, include_tests: bool) !void {
    const all_sections = &[_]Section{
        .cycles,
        .dead_exports,
        .hotspots,
        .stale_types,
    };
    try run(allocator, db, all_sections, limit, include_tests);
}
