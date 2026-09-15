const std = @import("std");
const sql = @import("sql.zig");
const output = @import("output.zig");
const session = @import("session.zig");
const project = @import("analyze/project.zig");
const file_checks = @import("analyze/file.zig");
const symbol_checks = @import("analyze/symbol.zig");
const sections = @import("analyze/sections.zig");
const targets = @import("analyze/targets.zig");
const common = @import("analyze/common.zig");
const live = @import("analyze/live.zig");

pub fn print_sections(io: std.Io, rendered: []const sections.RenderedSection) void {
    for (rendered) |sec| {
        output.print(io, "=== {s} ===\n", .{sec.title});
        if (sec.preface) |preface| {
            if (sec.lines.len > 0 and !std.mem.eql(u8, sec.lines[0], "(none)")) {
                output.print(io, "{s}\n", .{preface});
            }
        }
        for (sec.lines) |line| {
            output.print(io, "{s}\n", .{line});
        }
        output.print(io, "\n", .{});
    }
}

fn free_combined(allocator: std.mem.Allocator, combined: *std.ArrayList(sections.RenderedSection)) void {
    for (combined.items) |sec| {
        allocator.free(sec.title);
        for (sec.lines) |line| allocator.free(line);
        allocator.free(sec.lines);
    }
    combined.deinit(allocator);
}

fn append_owned_sections(
    allocator: std.mem.Allocator,
    combined: *std.ArrayList(sections.RenderedSection),
    owned_slice: []sections.RenderedSection,
) !void {
    try combined.appendSlice(allocator, owned_slice);
    allocator.free(owned_slice);
}

fn append_manual_section(
    allocator: std.mem.Allocator,
    combined: *std.ArrayList(sections.RenderedSection),
    title: []const u8,
    line: []const u8,
) !void {
    const title_owned = try allocator.dupe(u8, title);
    errdefer allocator.free(title_owned);
    const line_owned = try allocator.dupe(u8, line);
    errdefer allocator.free(line_owned);
    const lines = try allocator.alloc([]const u8, 1);
    lines[0] = line_owned;
    try combined.append(allocator, .{ .title = title_owned, .lines = lines, .preface = null });
}

pub fn run_project(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *sql.Db,
    limit: usize,
    include_tests: bool,
    scope: ?[]const u8,
    priority_arg: ?[]const u8,
    check_args: ?[]const []const u8,
    per_check_limit: ?usize,
) !void {
    const priorities = try sections.parse_priorities(allocator, priority_arg);
    defer if (priorities) |p| allocator.free(p);
    var unknown_part: ?[]const u8 = null;
    const check_keys = try sections.parse_checks(allocator, check_args, &unknown_part);
    defer if (unknown_part) |p| allocator.free(p);
    defer if (check_keys) |keys| {
        for (keys) |k| allocator.free(k);
        allocator.free(keys);
    };

    var budget = sections.RowBudget.init(limit);
    const rendered = try project.run_all(allocator, db, limit, include_tests, scope, priorities, &budget, check_keys, per_check_limit);
    defer sections.free_sections(allocator, rendered);
    print_sections(io, rendered);
}

pub fn run_for_target(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *sql.Db,
    project_root: []const u8,
    limit: usize,
    include_tests: bool,
    priority_arg: ?[]const u8,
    target: []const u8,
    path_scope: ?[]const u8,
    check_args: ?[]const []const u8,
    per_check_limit: ?usize,
) !void {
    const resolved = targets.resolve_analyze_target(allocator, db, target, project_root, path_scope) catch |err| switch (err) {
        error.AmbiguousFile => {
            std.debug.print("Error: ambiguous file '{s}'\n", .{target});
            std.process.exit(1);
        },
        error.TargetOutsidePathScope => {
            std.debug.print("Error: target '{s}' is outside --path scope\n", .{target});
            std.process.exit(1);
        },
        error.EmptyTarget => {
            std.debug.print("Error: analyze target cannot be empty\n", .{});
            std.process.exit(1);
        },
        else => return err,
    };
    defer {
        if (resolved.scope) |s| allocator.free(s);
        if (resolved.symbol_name) |s| allocator.free(s);
    }

    const priorities = try sections.parse_priorities(allocator, priority_arg);
    defer if (priorities) |p| allocator.free(p);
    var unknown_part: ?[]const u8 = null;
    const check_keys = try sections.parse_checks(allocator, check_args, &unknown_part);
    defer if (unknown_part) |p| allocator.free(p);
    defer if (check_keys) |keys| {
        for (keys) |k| allocator.free(k);
        allocator.free(keys);
    };

    var budget = sections.RowBudget.init(limit);
    var combined: std.ArrayList(sections.RenderedSection) = .empty;
    errdefer free_combined(allocator, &combined);

    switch (resolved.kind) {
        .dir => {
            const scope = resolved.scope.?;
            const proj = try project.run_all(allocator, db, limit, include_tests, scope, priorities, &budget, check_keys, per_check_limit);
            try append_owned_sections(allocator, &combined, proj);

            const all_files = try targets.list_dir_files(allocator, db, scope, include_tests);
            defer {
                for (all_files) |p| allocator.free(p);
                allocator.free(all_files);
            }

            var files = all_files;
            const total = files.len;
            if (total == 0) {
                std.debug.print("Note: no indexed files under {s} (check path or run scip-cli reindex)\n", .{scope});
            } else if (total > targets.MAX_DIR_FILES) {
                std.debug.print("Note: {d} indexed files under {s}; showing first {d} (analyze one file for full detail)\n", .{
                    total,
                    scope,
                    targets.MAX_DIR_FILES,
                });
                files = files[0..targets.MAX_DIR_FILES];
            }

            if (files.len > 0) {
                const title = try std.fmt.allocPrint(allocator, "Files in {s}", .{scope});
                defer allocator.free(title);
                const line = try std.fmt.allocPrint(allocator, "{d} shown of {d} indexed", .{ files.len, total });
                defer allocator.free(line);
                try append_manual_section(allocator, &combined, title, line);
            }

            for (files) |path| {
                if (budget.exhausted()) break;
                const file_secs = try file_checks.run_all_sections_only(allocator, db, path, limit, priorities, &budget, check_keys, per_check_limit);
                try append_owned_sections(allocator, &combined, file_secs);
            }
        },
        .file => {
            const scope = resolved.scope.?;
            const file_include = if (common.is_test_path(scope)) true else include_tests;
            const proj = try project.run_all(allocator, db, limit, file_include, scope, priorities, &budget, check_keys, per_check_limit);
            try append_owned_sections(allocator, &combined, proj);
            if (!budget.exhausted()) {
                const file_secs = try file_checks.run_all(allocator, db, scope, limit, priorities, &budget, check_keys, per_check_limit);
                try append_owned_sections(allocator, &combined, file_secs);
            }
        },
        .symbol => {
            const sym = try session.resolve_one_symbol(allocator, db, resolved.symbol_name.?, null, path_scope);
            defer {
                allocator.free(sym.symbol);
                allocator.free(sym.display_name);
            }
            const rendered = try symbol_checks.run_all(allocator, db, sym.id, limit, priorities, &budget, check_keys, per_check_limit);
            try append_owned_sections(allocator, &combined, rendered);
        },
    }

    const rendered = try combined.toOwnedSlice(allocator);
    defer sections.free_sections(allocator, rendered);
    print_sections(io, rendered);
}

pub fn run_all(
    allocator: std.mem.Allocator,
    io: std.Io,
    db: *sql.Db,
    project_root: []const u8,
    limit: usize,
    include_tests: bool,
    priority_arg: ?[]const u8,
    target: ?[]const u8,
    path_scope: ?[]const u8,
    check_args: ?[]const []const u8,
    per_check_limit: ?usize,
) !void {
    try live.bind_live(allocator, db);
    defer live.reset_live(allocator);

    if (target) |t| {
        try run_for_target(allocator, io, db, project_root, limit, include_tests, priority_arg, t, path_scope, check_args, per_check_limit);
        return;
    }
    try run_project(allocator, io, db, limit, include_tests, null, priority_arg, check_args, per_check_limit);
}
