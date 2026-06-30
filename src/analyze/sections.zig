const std = @import("std");
const sql = @import("../sql.zig");
const common = @import("common.zig");

pub const Priority = enum {
    high,
    medium,
    low,

    pub fn parse(name: []const u8) !Priority {
        const key = std.ascii.allocLowerString(std.heap.page_allocator, name) catch return error.UnknownPriority;
        defer std.heap.page_allocator.free(key);
        if (std.mem.eql(u8, key, "high") or std.mem.eql(u8, key, "1") or std.mem.eql(u8, key, "h")) {
            return .high;
        }
        if (std.mem.eql(u8, key, "medium") or std.mem.eql(u8, key, "2") or std.mem.eql(u8, key, "m")) {
            return .medium;
        }
        if (std.mem.eql(u8, key, "low") or std.mem.eql(u8, key, "3") or std.mem.eql(u8, key, "l")) {
            return .low;
        }
        return error.UnknownPriority;
    }

    pub fn label(self: Priority) []const u8 {
        return switch (self) {
            .high => "high",
            .medium => "medium",
            .low => "low",
        };
    }
};

pub const CheckFn = *const fn (
    std.mem.Allocator,
    *sql.Db,
    usize,
    bool,
    ?[]const u8,
) anyerror![]const []const u8;

pub const Check = struct {
    key: []const u8,
    priority: Priority,
    title: []const u8,
    run: CheckFn,
    false_positive_preface: ?[]const u8 = null,

    pub fn labeled_title(self: Check, allocator: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(allocator, "[{s}] {s}", .{ self.priority.label(), self.title });
    }
};

pub const RenderedSection = struct {
    title: []const u8,
    lines: []const []const u8,
    preface: ?[]const u8,
};

pub const RowBudget = struct {
    remaining: usize,

    pub fn init(limit: usize) RowBudget {
        return .{ .remaining = limit };
    }

    pub fn exhausted(self: RowBudget) bool {
        return self.remaining <= 0;
    }
};

const FALSE_POSITIVE_PREFACES = std.StaticStringMap([]const u8).initComptime(.{
    .{ "dead_exports", "SCIP may miss dynamic loading (loadFiles, GraphQL) and default-export object members — verify with rdeps/rg before deleting." },
    .{ "unreferenced", "No mentions in the index — symbols may still run via dynamic import or side-effect registration." },
    .{ "same_file_only", "Referenced only in the defining file — often handlers or private helpers, not dead exports." },
    .{ "stale_types", "No cross-file refs in the index — may still be used in-file or as a type-only shape." },
    .{ "cycles", "Remaining cycles may be barrel re-exports; confirm before refactoring." },
});

fn preface_for(check: Check) ?[]const u8 {
    if (check.false_positive_preface) |p| {
        return p;
    }
    return FALSE_POSITIVE_PREFACES.get(check.key);
}

fn priority_order(p: Priority) u8 {
    return switch (p) {
        .high => 0,
        .medium => 1,
        .low => 2,
    };
}

pub fn parse_priorities(allocator: std.mem.Allocator, value: ?[]const u8) !?[]Priority {
    const raw = value orelse return null;
    if (raw.len == 0) return null;

    var out: std.ArrayList(Priority) = .empty;
    errdefer out.deinit(allocator);

    var parts = std.mem.tokenizeAny(u8, raw, ",");
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len == 0) continue;
        try out.append(allocator, try Priority.parse(trimmed));
    }

    if (out.items.len == 0) return null;
    return try out.toOwnedSlice(allocator);
}

pub fn priorities_contains(set: ?[]const Priority, p: Priority) bool {
    const priorities = set orelse return true;
    for (priorities) |item| {
        if (item == p) return true;
    }
    return false;
}

pub fn run_checks(
    allocator: std.mem.Allocator,
    checks: []const Check,
    db: *sql.Db,
    _: usize,
    priorities: ?[]const Priority,
    include_tests: bool,
    scope: ?[]const u8,
    budget: *RowBudget,
) ![]RenderedSection {
    var selected: std.ArrayList(Check) = .empty;
    defer selected.deinit(allocator);

    for (checks) |check| {
        if (priorities_contains(priorities, check.priority)) {
            try selected.append(allocator, check);
        }
    }

    std.mem.sort(Check, selected.items, {}, struct {
        fn lessThan(_: void, a: Check, b: Check) bool {
            const ao = priority_order(a.priority);
            const bo = priority_order(b.priority);
            if (ao != bo) return ao < bo;
            return std.mem.order(u8, a.key, b.key) == .lt;
        }
    }.lessThan);

    var sections: std.ArrayList(RenderedSection) = .empty;
    errdefer {
        for (sections.items) |sec| {
            allocator.free(sec.title);
            for (sec.lines) |line| allocator.free(line);
            allocator.free(sec.lines);
        }
        sections.deinit(allocator);
    }

    for (selected.items) |check| {
        if (budget.exhausted()) break;

        var lines = try check.run(allocator, db, budget.remaining, include_tests, scope);
        errdefer {
            for (lines) |line| allocator.free(line);
            allocator.free(lines);
        }

        var lines_copy: []const []const u8 = lines;

        if (lines.len == 0 or (lines.len == 1 and std.mem.eql(u8, lines[0], "(none)"))) {
            for (lines) |line| allocator.free(line);
            allocator.free(lines);
            lines_copy = try empty_lines(allocator);
        } else if (lines.len > budget.remaining) {
            for (lines[budget.remaining..]) |line| allocator.free(line);
            lines_copy = try allocator.realloc(lines, budget.remaining);
            budget.remaining = 0;
        } else {
            budget.remaining -= lines.len;
        }

        const title = try check.labeled_title(allocator);
        const preface = if (lines_copy.len > 0 and !std.mem.eql(u8, lines_copy[0], "(none)"))
            preface_for(check)
        else
            null;

        try sections.append(allocator, .{
            .title = title,
            .lines = lines_copy,
            .preface = preface,
        });
    }

    return try sections.toOwnedSlice(allocator);
}

pub fn free_sections(allocator: std.mem.Allocator, sections: []RenderedSection) void {
    for (sections) |sec| {
        allocator.free(sec.title);
        for (sec.lines) |line| allocator.free(line);
        allocator.free(sec.lines);
    }
    allocator.free(sections);
}

pub fn empty_lines(allocator: std.mem.Allocator) ![]const []const u8 {
    const lines = try allocator.alloc([]const u8, 1);
    lines[0] = try allocator.dupe(u8, "(none)");
    return lines;
}

pub fn none_if_empty(allocator: std.mem.Allocator, lines: *std.ArrayList([]const u8)) ![]const []const u8 {
    if (lines.items.len == 0) {
        return empty_lines(allocator);
    }
    return try lines.toOwnedSlice(allocator);
}
